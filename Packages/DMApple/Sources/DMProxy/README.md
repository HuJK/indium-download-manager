# DMProxy

The local proxy of the web area: plan section 10 (嗅探, 代理接手).

`WebProxyCertificate.swift`, `WebProxyHTTP.swift`, `WebProxyPolicy.swift` and `WebProxyServer.swift`
are copied from iDroid (`kernarium-webnet/Andarium/AndariumCore/Sources/AndariumCore`), which
licenses them GPL-2.0-or-later. What needs no Apple framework (messages, HTTP, policy, cookies, content codings) is in
`DMKit`'s `DMSniff`, for every platform; the connections and TLS are here. Indium uses them under GPLv3 (the "or later" option), like the rest
of the app. Their SPDX lines stay as they were.

Changes from iDroid's copy (2026-12-20):

- iOS 17: the TLS listener reads the client's server name with `sec_protocol_metadata_get_server_name`
  before iOS 18.5 / macOS 15.5 (`sec_protocol_metadata_copy_server_name` is newer).
- A decision point when a response's head arrives (`WebProxyHandler.responded`): the app sees every
  response (sniffing) and may take one over (`WebProxyDecision.take`). A taken response goes on into
  the app's sink; the page gets the status and headers with `X-Indium-Taken` and then the connection
  closes, without the body.
- A taken request asked again within 3 seconds (URLSession retries a cut-off response) gets the
  same head again without reaching the server, so the server sees it once.
- A taken body the app stopped ends with an error, also when the response had no length.
- `WebProxyRequest.navigation`: page and frame loads, from `Sec-Fetch-Dest`, or for plain HTTP (where
  WebKit sends no fetch metadata) from an `Accept` that asks for HTML first.
- The proxy's realm says Indium.
