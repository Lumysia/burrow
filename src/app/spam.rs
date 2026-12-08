use super::{App, circle::person};
use crate::Error;

#[derive(Clone, Debug, uniffi::Record)]
pub struct MarkInfo {
    pub person: String,
    pub blocked: bool,
    pub muted: bool,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct InviteInfo {
    pub id: String,
    pub link: String,
    pub uses: Option<u32>,
    pub used: u32,
    pub expires: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct CodeMatch {
    pub person: String,
    pub name: String,
    pub fields: std::collections::HashMap<String, String>,
    pub invite: String,
}

const DAY: u64 = 24 * 60 * 60;

impl App {
    pub async fn block(&self, who: &str) -> Result<(), Error> {
        self.node.block(person(who)?).await?;
        self.forget_profile(who);
        self.save_now().await
    }

    pub async fn unblock(&self, who: &str) -> Result<(), Error> {
        self.node.unblock(person(who)?);
        self.save_now().await
    }

    pub async fn mute(&self, who: &str, muted: bool) -> Result<(), Error> {
        self.node.mute(person(who)?, muted);
        self.save_now().await
    }

    pub fn marks(&self) -> Vec<MarkInfo> {
        self.node.circle().marks().into_iter().map(|(p, m)| MarkInfo { person: p.to_text(), blocked: m.blocked, muted: m.muted }).collect()
    }

    pub(crate) fn is_muted(&self, who: &str) -> bool {
        crate::PersonId::from_text(who).is_some_and(|p| self.node.circle().muted(&p))
    }

    pub async fn new_invite(&self, uses: Option<u32>, days: Option<u32>) -> Result<InviteInfo, Error> {
        if uses == Some(0) {
            return Err(Error::Refused("an invite needs at least one use".into()));
        }
        let invite = self
            .node
            .new_invite(uses, days.map(|d| u64::from(d) * DAY))
            .ok_or_else(|| Error::Refused("this device has no person yet".into()))?;
        self.save_now().await?;
        let id = crate::invite_id(&invite.ticket);
        self.invites().into_iter().find(|i| i.id == id).ok_or_else(|| Error::Refused("the invite closed at once".into()))
    }

    pub async fn find_by_code(&self, code: &str) -> Result<CodeMatch, Error> {
        let found = self.node.find_by_code(code).await?;
        Ok(CodeMatch {
            person: found.invite.person.to_text(),
            name: found.name,
            fields: found.fields.into_iter().collect(),
            invite: found.invite.link(self.scheme()),
        })
    }

    pub fn invites(&self) -> Vec<InviteInfo> {
        self.node
            .invites()
            .into_iter()
            .map(|(state, invite)| InviteInfo {
                id: state.id,
                link: invite.link(self.scheme()),
                uses: state.limit,
                used: state.used,
                expires: state.expires,
            })
            .collect()
    }

    pub async fn revoke_invite(&self, id: &str) -> Result<(), Error> {
        self.node.revoke_invite(id.trim())?;
        self.save_now().await
    }
}
