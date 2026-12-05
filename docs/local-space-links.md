# Local Space navigation
On macOS, an `apexagent://space/<Space UUID>` link asks the running ApexAgent
app to show that Space if it is already in the current local store. Swift
clients compiling against ApexAgentCore can create the link with
`DeepLinkRouter.url(for: .space(id: spaceID))`.

This link is not an invite, database API, or headless command. It starts no
agent work and does not post messages or change permissions. An unknown UUID
does not change the selection. Query parameters, fragments, and extra path
segments are not part of this route.
