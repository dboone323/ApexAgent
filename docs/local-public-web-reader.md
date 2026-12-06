# Public web reader: allowed destinations

In ApexAgent, open **Settings → Public Web Reader**. Enter one permitted HTTP(S) origin per line, such as https://swift.org, then choose **Save Allowed Origins**. The public reader is off until an origin is saved. Clear and save the list to turn it off again. Changes apply to new reads; they do not cancel an in-flight read.

Scheme, hostname, and effective port must match exactly, including on redirects. An entry for one hostname does not include subdomains. List every authorized origin explicitly, and do not list services requiring sign-in. Paths, query strings, fragments, and credentials are invalid allowlist entries. The model can request a URL but cannot supply or change the allowlist as a reader tool argument.

The reader uses a separate anonymous session for each call, without shared cookies, cache, stored URL credentials, or client authentication. It keeps normal TLS certificate checks and the existing SSRF checks. This is application-level origin checking, not IP pinning or a firewall; it does not prove DNS-level isolation or change the interactive browser or VM.
