use serde::Deserialize;

use super::MailAccount;

#[derive(Deserialize)]
struct Created {
    email: String,
    password: String,
}

pub(crate) async fn create(client: &reqwest::Client, relay: &str) -> Result<MailAccount, String> {
    let relay = relay.trim().trim_end_matches('.').to_lowercase();
    let url = url::Url::parse(&format!("https://{relay}/new")).map_err(|_| format!("not a relay name: {relay}"))?;
    let answer = client.post(url).send().await.map_err(|e| e.to_string())?;
    if !answer.status().is_success() {
        return Err(format!("{relay} answered {}", answer.status()));
    }
    let body = answer.bytes().await.map_err(|e| e.to_string())?;
    let created: Created = serde_json::from_slice(&body).map_err(|e| e.to_string())?;
    MailAccount::on_relay(created.email, created.password, &relay).checked().map_err(|e| e.to_string())
}
