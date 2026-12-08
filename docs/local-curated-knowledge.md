# Local curated knowledge in Spaces

This first slice adds two optional, owner-managed reference facts to local Space turns. It does not use or write agent memory. Hosted models receive neither fact; provider selection and fallback are unchanged.

Use the `curated-knowledge` directory under ApexAgent's local `~/.apex` storage. An owner can create it and add:

- `app.txt`: one fact visible to local model turns in every Space.
- `space-<lowercase-space-uuid>.txt`: one fact visible only to local turns in that Space. Use the UUID from the Space URL. The Space name and workspace directory are not used for lookup.

For example, the app-wide file might contain “Our team uses Central time.” One Space file might contain “The current release codename is Juniper.” Each file must be an ordinary, single-link UTF-8 text file of at most 1,024 bytes, with one nonempty line (a trailing newline is fine). Blank, invalid, oversized, and linked files are ignored. A missing Space file does not suppress the app-wide fact. Removing a file removes the fact from future turns.

There is no in-app editor, document ingestion, or rule-precedence feature in this slice. Store facts rather than instructions, credentials, or information you would not want the Space's participants to see in an agent reply.

For an exact local lookup in a Space channel, send `@agent /curated app`,
`@agent /curated space`, or `@agent /curated both` (replace `agent` with the
actual teammate handle). The reply is rendered directly from the approved local
fact files. A missing or rejected record is shown as `UNAVAILABLE`. It does
not call a model, infer from the Space name, or dispatch any mentioned agents.
Ordinary conversation continues through the usual model and tool policies.
