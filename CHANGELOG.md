# Changelog

## 1.5.0

- Use WebMCPTransport with an application-provided browser bridge, or create MCP tool declarations for calls executed outside the SDK. Connect to servers that advertise the MCP Events extension and accept signed webhook delivery IDs independently of event IDs. Failed HTTP POST calls preserve HTTP status, URL and response body alongside JSON-RPC error details. Reviewed npm @ai-sdk/mcp 2.0.102 to 2.0.106. Offline validation passed with 56 owning packages, 3839 reported owning tests, 1761 compatibility tests and 55 tooling tests. The source audit records matching-release changes and retained coverage gaps. Paid provider calls were skipped.
  Compatibility: Existing Swift client selectors remain available. Forwarded tools have an executor-free typed representation with explicit executor binding for tool loops. The new browser bridge is additive.
