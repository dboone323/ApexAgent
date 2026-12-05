# Signed local Space team templates

Version 1 describes only a selected title, channel names/topics, and role
labels. Signing protects those values against modification; it does not encrypt
them, establish identity by itself, or authorize agent actions. The caller
supplies a public key they already trust separately from the file.

This codec has no publishing, key storage, or app import path. It does not
serialize live Space snapshots, invites, membership, conversations, memory,
permissions, or executable skills. A future UI should show the chosen fields
and signing identity before export or import and should not activate rules or
agent tools as a side effect.
