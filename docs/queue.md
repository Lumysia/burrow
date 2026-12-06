# Queue

Known gaps and rare issues, in no particular order.

- The listener proves itself first in the handshake, so anyone who knows a device's endpoint id can dial it and read its person's device list. Hiding it until the dialler has proven itself costs a round trip; weigh this with the censorship work (design.md, "Under a censoring network").
- Datagrams carry a counter but there is no replay window; QUIC's own protection covers replays today.
