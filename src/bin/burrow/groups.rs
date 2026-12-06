use burrow::{
    app::{GroupInfo, MomentAudience, MomentInfo},
    groups::Role,
};
use serde_json::{Value, json};

use crate::{
    act::{Daemon, attach_files, text},
    inbox::{attachment_id, hex},
    wire::Request,
};

fn role(text: &str) -> Result<Role, String> {
    match text {
        "reader" => Ok(Role::Reader),
        "member" => Ok(Role::Member),
        "inviter" => Ok(Role::Inviter),
        "admin" => Ok(Role::Admin),
        other => Err(format!("a role is reader, member, inviter or admin, not {other}")),
    }
}

fn role_name(role: Role) -> &'static str {
    match role {
        Role::Reader => "reader",
        Role::Member => "member",
        Role::Inviter => "inviter",
        Role::Admin => "admin",
    }
}

fn group(info: &GroupInfo) -> Value {
    json!({
        "group": info.group,
        "conversation": info.conversation,
        "name": info.name,
        "role": info.role.map(role_name),
        "members": info.members,
        "active": info.active,
    })
}

pub fn moment(info: &MomentInfo) -> Value {
    json!({
        "moment": hex(&info.moment),
        "owner": info.owner,
        "mine": info.mine,
        "sent": info.sent,
        "text": info.text,
        "group": info.group,
        "attachments": info.attachments.iter().map(|a| json!({ "id": attachment_id(a), "name": a.name, "size": a.size })).collect::<Vec<_>>(),
        "comments": info.comments.iter().map(|c| json!({ "by": c.by, "sent": c.sent, "text": c.text })).collect::<Vec<_>>(),
        "likes": info.likes,
    })
}

fn moment_id(text: &str) -> Result<Vec<u8>, String> {
    data_encoding::HEXLOWER_PERMISSIVE.decode(text.trim().as_bytes()).map_err(|_| format!("not a moment id: {text}"))
}

impl Daemon {
    pub async fn act_groups(&self, request: Request) -> Result<Value, String> {
        let app = &self.app;
        let node = app.network();
        match request {
            Request::Groups => Ok(json!({ "groups": app.groups().await.iter().map(group).collect::<Vec<_>>() })),
            Request::GroupCreate { name, members } => Ok(group(&app.create_group(name, members).await.map_err(text)?)),
            Request::GroupMembers { group } => {
                let members = app.group_members(&group).await.map_err(text)?;
                let members: Vec<Value> = members
                    .iter()
                    .map(|m| json!({ "person": m.person, "role": role_name(m.role), "devices": m.devices, "friend": m.friend }))
                    .collect();
                Ok(json!({ "group": group, "members": members }))
            }
            Request::GroupAdd { group, person, role: named } => {
                app.add_to_group(&group, &person, role(&named)?).await.map_err(text)?;
                Ok(json!({ "group": group, "added": person, "role": named }))
            }
            Request::GroupRemove { group, person } => {
                app.remove_from_group(&group, &person).await.map_err(text)?;
                Ok(json!({ "group": group, "removed": person }))
            }
            Request::GroupRole { group, person, role: named } => {
                app.set_group_role(&group, &person, role(&named)?).await.map_err(text)?;
                Ok(json!({ "group": group, "person": person, "role": named }))
            }
            Request::GroupLeave { group } => {
                app.leave_group(&group).await.map_err(text)?;
                Ok(json!({ "left": group }))
            }
            Request::GroupRename { group, name } => {
                app.rename_group(&group, name.clone()).await.map_err(text)?;
                Ok(json!({ "group": group, "name": name }))
            }
            Request::GroupSay { group, text: words, reply, attach } => {
                if words.is_empty() && attach.is_empty() {
                    return Err("which text? (or --attach a file)".into());
                }
                let attachments = attach_files(node, attach).await?;
                let reply =
                    reply.as_deref().map(|id| data_encoding::HEXLOWER_PERMISSIVE.decode(id.as_bytes())).transpose().map_err(text)?;
                let sent = app.send_to_group(&group, words, reply, attachments).await.map_err(text)?;
                Ok(json!({ "id": hex(&sent.id), "seq": sent.seq }))
            }
            Request::Moments { before, limit } => {
                Ok(json!({ "moments": app.moments(before, limit).await.iter().map(moment).collect::<Vec<_>>() }))
            }
            Request::MomentPost { text: words, attach, group, to } => {
                if words.is_empty() && attach.is_empty() {
                    return Err("which text? (or --attach a file)".into());
                }
                let audience = match group {
                    Some(group) if to.is_empty() => MomentAudience::Group { group },
                    Some(_) => return Err("a moment goes to a group or to friends, not both".into()),
                    None => MomentAudience::Friends { people: to },
                };
                let attachments = attach_files(node, attach).await?;
                Ok(moment(&app.post_moment(words, attachments, audience).await.map_err(text)?))
            }
            Request::MomentComment { moment: id, text: words } => {
                app.comment_moment(moment_id(&id)?, words).await.map_err(text)?;
                Ok(json!({ "commented": id }))
            }
            Request::MomentLike { moment: id, liked } => {
                app.like_moment(moment_id(&id)?, liked).await.map_err(text)?;
                Ok(json!({ "moment": id, "liked": liked }))
            }
            Request::MomentDelete { moment: id } => {
                app.delete_moment(moment_id(&id)?).await.map_err(text)?;
                Ok(json!({ "deleted": id }))
            }
            _ => Err("not a group or moment command".into()),
        }
    }
}
