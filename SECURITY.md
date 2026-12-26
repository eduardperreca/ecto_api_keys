# Security policy

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub:
[Report a vulnerability](https://github.com/eduardperreca/ecto_api_keys/security/advisories/new).
Don't open a public issue or pull request for it.

Include what you found, how to reproduce it, and which version you used. You
should get a first answer within a week. Once a fix is released, the advisory is
published with credit to you, unless you prefer not to be named.

## Supported versions

Only the latest release gets security fixes.

## Scope

Examples of what counts: a way to authenticate with a key that is revoked,
expired or wrong; anything that reveals a key's secret or makes stored hashes
usable as keys; ways to get the plug to accept a request it should reject.

How an application stores or logs the full key after `create/3` returns it is
up to the application.
