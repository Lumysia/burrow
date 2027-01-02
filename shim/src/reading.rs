use std::{
    future::Future,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use futures_util::{StreamExt, stream::FuturesUnordered};
use tokio::{
    task::JoinHandle,
    time::{Instant, timeout_at},
};

const GRACE: Duration = Duration::from_secs(1);
const SLOWER_THAN_FIRST: u32 = 2;

#[derive(Clone, Default)]
pub(crate) struct Answering(Arc<AtomicBool>);

pub(crate) struct Reading<T> {
    expected: bool,
    answer: JoinHandle<Result<Vec<T>, String>>,
}

impl Answering {
    pub(crate) fn read<T: Send + 'static>(&self, asked: impl Future<Output = Result<Vec<T>, String>> + Send + 'static) -> Reading<T> {
        let answering = self.0.clone();
        Reading {
            expected: answering.load(Ordering::Relaxed),
            answer: tokio::spawn(async move {
                let answer = asked.await;
                answering.store(answer.is_ok(), Ordering::Relaxed);
                answer
            }),
        }
    }
}

pub(crate) async fn collect<T>(readings: Vec<Reading<T>>) -> Result<Vec<T>, String> {
    let started = Instant::now();
    let mut expected = readings.iter().filter(|reading| reading.expected).count();
    let mut open = readings.into_iter().map(|reading| async move { (reading.expected, reading.answer.await.unwrap_or_else(|error| Err(error.to_string()))) }).collect::<FuturesUnordered<_>>();
    let mut found = Vec::new();
    let mut errors = Vec::new();
    let mut first = None;
    let mut until: Option<Instant> = None;
    while let Some((was_expected, answer)) = match until {
        None => open.next().await,
        Some(at) => timeout_at(at, open.next()).await.ok().flatten(),
    } {
        expected -= usize::from(was_expected);
        match answer {
            Ok(items) => {
                first.get_or_insert_with(|| started.elapsed());
                found.extend(items);
            }
            Err(error) => errors.push(error),
        }
        let limit = if found.is_empty() {
            first.filter(|_| expected == 0).map(|first| started + first + GRACE.max(first * SLOWER_THAN_FIRST))
        } else {
            Some(Instant::now() + GRACE)
        };
        until = until.into_iter().chain(limit).min();
    }
    if first.is_none() && !errors.is_empty() { Err(errors.join("; ")) } else { Ok(found) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn after(relay: &Answering, millis: u64, answer: Option<Vec<u8>>) -> Reading<u8> {
        relay.read(async move {
            tokio::time::sleep(Duration::from_millis(millis)).await;
            answer.ok_or_else(|| format!("silent after {millis} ms"))
        })
    }

    async fn timed(readings: Vec<Reading<u8>>) -> (Vec<u8>, u128) {
        let started = Instant::now();
        (collect(readings).await.unwrap(), started.elapsed().as_millis())
    }

    #[tokio::test(start_paused = true)]
    async fn an_empty_read_ends_without_the_relay_that_never_answers() {
        let (live, dead) = (Answering::default(), Answering::default());
        for _ in 0..2 {
            assert_eq!(timed(vec![after(&live, 300, Some(vec![])), after(&dead, 8000, None)]).await, (vec![], 1300));
        }
        assert_eq!(timed(vec![after(&live, 1500, Some(vec![])), after(&dead, 8000, None)]).await, (vec![], 4500));
    }

    #[tokio::test(start_paused = true)]
    async fn when_no_relay_answers_each_error_is_told() {
        let (one, other) = (Answering::default(), Answering::default());
        assert_eq!(collect(vec![after(&one, 10, None), after(&other, 20, None)]).await, Err("silent after 10 ms; silent after 20 ms".to_owned()));
        assert_eq!(collect(vec![after(&one, 10, None), after(&other, 20, Some(vec![]))]).await, Ok(vec![]));
    }

    #[tokio::test(start_paused = true)]
    async fn a_relay_that_answered_last_time_is_waited_for() {
        let (quick, slow) = (Answering::default(), Answering::default());
        assert_eq!(timed(vec![after(&quick, 100, Some(vec![])), after(&slow, 5000, Some(vec![7]))]).await, (vec![], 1100));
        tokio::time::sleep(Duration::from_secs(5)).await;
        assert_eq!(timed(vec![after(&quick, 100, Some(vec![])), after(&slow, 5000, Some(vec![7]))]).await, (vec![7], 5000));
    }

    #[tokio::test(start_paused = true)]
    async fn a_relay_that_stopped_answering_is_waited_out_once() {
        let (live, lost) = (Answering::default(), Answering::default());
        timed(vec![after(&live, 100, Some(vec![])), after(&lost, 100, Some(vec![]))]).await;
        assert_eq!(timed(vec![after(&live, 100, Some(vec![])), after(&lost, 8000, None)]).await.1, 8000);
        assert_eq!(timed(vec![after(&live, 100, Some(vec![])), after(&lost, 8000, None)]).await.1, 1100);
    }

    #[tokio::test(start_paused = true)]
    async fn a_found_record_waits_one_grace_for_newer_ones_and_failures_are_no_answer() {
        let relays = [Answering::default(), Answering::default(), Answering::default()];
        assert_eq!(timed(vec![after(&relays[0], 300, Some(vec![1])), after(&relays[1], 900, Some(vec![2])), after(&relays[2], 8000, None)]).await, (vec![1, 2], 1300));
        assert_eq!(timed(vec![after(&relays[2], 10, None), after(&relays[0], 3000, Some(vec![3]))]).await, (vec![3], 3000));
    }
}
