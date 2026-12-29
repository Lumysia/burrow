# Media: voice, calls and game sharing

How live sound, pictures and controller input travel between devices. This is the design to build from; a part that code and tests come to state is deleted here. Status: nothing below is built yet.

Burrow moves tracks and says who is in a call. The app records, draws and plays. The codec side of voice (Opus, jitter buffer, mixing) is a product of its own, `BurrowVoice`, so an app without calls doesn't carry it and Linux tests can run it.

## What it is made of

| Piece | Choice | Why |
|---|---|---|
| Track | One device's stream of one kind: `voice`, `game sound`, `picture`, `input`. A track is a run of frames, each with a number and a time; a late frame is dropped, never waited for | One model for every phase, so sharing a game adds kinds and no second system |
| Way in | A link channel named `media` (`Link.open`), beside `live` and not on `LiveSession` | A live channel resumes and resends, and sends a datagram that is too big reliably. Media wants neither. A device without calls closes a channel it doesn't know, so old and new versions still link |
| Direction | Each device opens its own `media` channel to every device that should get its tracks. The channel's stream carries what must arrive (hello, tracks, muted, what the receiver wants, its reports), its datagrams carry voice and input | Nothing to arbitrate when both start at once, as with `status`. After a lost link it is simply opened again |
| Pictures | One one-way QUIC stream per frame, with a priority and a deadline after which it is reset | A lost packet holds up one frame only, and a frame costs one call into the shim |
| Room game packets | Stay as they are (`Room.sendDatagram`), the reliable way for big ones included | Games put full-size network packets in there, which don't fit a datagram on every path |

## Transport

| Change | Why |
|---|---|
| `EndpointConfig` names the congestion control; links use BBRv3 | In a simulated 8 Mbit/s link, voice beside a file took 55-236 ms (median) with Cubic and 26-32 ms with BBRv3. noq calls its BBRv3 experimental and it gives way above 2 % loss, so pictures get their own comparison before they ship |
| The datagram queue is 64 KiB instead of 1 MiB | The queue is first in, first out for the whole link and drops the oldest when full. Voice and a room's game packets share it, so its length is the longest voice can wait there |
| The shim sends and receives one-way frames (priority, deadline) and reports round trip, loss, rate and queue space per link | The picture's bitrate and the pace of files follow them |
| Files yield to calls: their streams get the lowest priority, and on every link of the device their pace falls while a call's delay rises above its floor and grows back when it doesn't. They never stop | A download to another device fills the same uplink, where priority can't help. Friends talk while one of them downloads the game, so stopping it would be wrong |

## Who sends to whom

| Case | Shape | Cost |
|---|---|---|
| Call in a chat or group | Each device to each other device (mesh), up to 8 | About 60 kbit/s up per listener. Group members' devices already link to each other, so a call shows no address that isn't shown today |
| Voice in a room | Through the host, which passes on the 4 loudest voices | Guests who aren't friends don't learn each other's address. With 8 people the host sends 7 x 4 voices, about 1.7 Mbit/s, instead of 7 x 7 |
| Shared game | From the player to each viewer, 2 to 4 | Encoded once, sent per viewer |

Loudness travels in the voice frame's header, inside the link's encryption.

## Calls

- A conversation has at most one call: it exists while at least one device is in it, and has no id. Two people who start at the same moment are in the same call, and nothing can keep ringing after the last one left.
- A device in a call opens `media` to every linked device of the conversation's people. The open channel means "in the call"; when it closes, or the link drops, that device is out. Nothing is stored. Statuses can't carry this, because they reach friends only and group members need not be friends.
- A person is in a call with one device; joining on another moves it.
- Starting a call writes one message of a kind of its own into the conversation, with an end time of 60 s for ringing. Declining is shared with the person's own devices. Ringing a device whose app is closed is the doorbell's job (`RingReason.call`), and it can only say that something is new.
- Only people of the conversation are let in; a room lets in only guests who have a seat, and its host can silence one for everyone. Public rooms start with voice off, because a voice gives away who a one-time identity is.

## Voice

| Choice | Why |
|---|---|
| Opus 1.6 (BSD) from its source as a C target, 20 ms frames, 32 kbit/s, constant bitrate, no silence gaps | Packet sizes that follow speech leak it through encryption ([RFC 6562](https://www.rfc-editor.org/rfc/rfc6562)). Muted sends nothing |
| Our own jitter buffer over Opus's loss concealment, tested against recorded loss and delay | WebRTC brings a second connection stack. Its audio part stays the fallback if ours sounds worse at 3-5 % loss |

## Keys

Links are already encrypted end to end with fresh keys, and relays see ciphertext. In every shape above each device that handles media is in the call or the room, so a second layer (SFrame, [RFC 9605](https://www.rfc-editor.org/rfc/rfc9605)) would hide nothing from anyone, and it can't prove who spoke. It must land before the first forwarder that isn't a participant, such as a relay fanning out a shared game or a host that runs without a person. The hello carries a version, so adding it needs no other change.

## What people are told

- People in a direct call see each other's network address, as with any link between them.
- A relay sees which two devices talk, when and how much, never what.
- A room's host passes the voices on, so a changed app on the host could alter them.
- A closed iPhone shows "Something new" for a call, if its owner gave it a push address, and doesn't ring.
- Over the default relays, voice only. A shared game needs a direct path or a relay of one's own.
