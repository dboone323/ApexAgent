# GitHub for one Space
In a Space header, open the link button. This owner-operated connection does not register a tool or expose credentials to agents.

1. Create a GitHub **App**, not a broad GitHub OAuth App. Enable Device Flow and expiring user access tokens. Set repository **Issues: Read and write** (Metadata read is automatic); leave other permissions off. Install only on the one repository you intend to use. GitHub Free supports this setup. The repository and the user’s permissions still apply.
2. Enter the app’s public **client ID** (not App ID, client secret, personal token, or private key) and the exact `owner/repository`. Get the code, open the fixed GitHub authorization page, and approve it yourself. This stores an expiring access token for this specific Space in macOS Keychain. Refresh tokens are not retained: reconnect when it expires.
3. Enable the connection explicitly. Read one issue by number. Only after reviewing it, type and separately confirm a comment. The app checks the saved repository identity and refuses pull requests, redirects, and writes to other repositories. There is no arbitrary URL or command execution.
4. Disable to block new reads and writes. To replace an expired or unwanted grant, **Forget Local Connection**; to revoke it at GitHub, remove the authorized GitHub App yourself. Disabling cannot recall an HTTP request already sent.

For live verification use a test repository and a non-sensitive test issue. Do not authorize a production app or post to a real issue just to test the connector. Google, Slack, delegated access, and token refresh are out of this slice.

- [GitHub App device authorization](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app)
- [GitHub App permissions](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/choosing-permissions-for-a-github-app)
