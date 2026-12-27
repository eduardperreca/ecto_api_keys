# Revoking keys leaked on GitHub

When someone pushes one of your API keys to a public GitHub repository, GitHub
can tell you. Through its
[secret scanning partner program](https://docs.github.com/en/code-security/secret-scanning/secret-scanning-partnership-program/secret-scanning-partner-program),
GitHub matches your key pattern against public repositories, issues, gists,
npm packages and Actions logs, and POSTs every match to an endpoint you give
it. `EctoApiKeys.SecretScanningPlug` is that endpoint: it checks GitHub's
signature, revokes each reported key and answers in the format GitHub expects.

Joining the program is up to you and GitHub. The library only provides the
endpoint.

## 1. Add the endpoint

GitHub signs the raw request body, so the plug has to read the body before
`Plug.Parsers` does. Put it in your endpoint, above `Plug.Parsers`:

```elixir
# lib/my_app_web/endpoint.ex
plug EctoApiKeys.SecretScanningPlug,
  repo: MyApp.Repo,
  path: "/github/secret-scanning"

plug Plug.Parsers,
  parsers: [:urlencoded, :multipart, :json],
  # ...
```

Only `POST /github/secret-scanning` is handled; every other request passes
through. The plug raises if it finds the body already parsed, so a wrong
position shows up on the first request.

The signing keys are fetched from
`https://api.github.com/meta/public_keys/secret_scanning` over verified TLS and
cached for an hour. A request signed with a key identifier that isn't in the
cache refetches the list, at most every 10 minutes, so forged requests can't
use up GitHub's rate limit. Fetching needs OTP 25 or later. A request with a missing or
wrong signature gets a 401 and changes nothing.

## 2. Tell the owner

A reported key is revoked right away, so whatever used it stops working. Let
the owner know with a telemetry handler:

```elixir
# lib/my_app/application.ex, in start/2
:telemetry.attach(
  "api-key-leaks",
  [:ecto_api_keys, :secret_scanning, :leak],
  &MyApp.ApiKeyLeaks.handle_event/4,
  nil
)
```

```elixir
defmodule MyApp.ApiKeyLeaks do
  def handle_event(_event, _measurements, %{api_key: api_key, url: url}, _config) do
    MyApp.Accounts.deliver_leaked_key_email(api_key.owner_id, api_key.name, url)
  end
end
```

The metadata has the revoked `:api_key` row, the `:url` where GitHub found it
(may be empty), the `:source` (`"commit"`, `"issue_comment"`, `"npm"` and so
on) and the `:type` you registered.

To decide yourself instead of revoking, for example to only warn about test
keys, pass `:on_leak`:

```elixir
plug EctoApiKeys.SecretScanningPlug,
  repo: MyApp.Repo,
  path: "/github/secret-scanning",
  on_leak: &MyApp.ApiKeyLeaks.leaked/2
```

`leaked/2` gets the key row and the match map GitHub sent. Nothing is revoked
then; the telemetry event is still emitted.

## 3. Register your pattern

Email `secret-scanning@github.com` to join the program. GitHub asks for:

- a name for the secret type, such as `myapp_api_key`. It comes back as `type`
  in each match.
- the regular expression of your keys. With a prefix of your own:

  ```
  myapp_live_[a-z2-7]{13}_[a-z2-7]{59}
  ```

  The last 7 characters are a CRC32 checksum of the rest of the key, which
  GitHub recommends because it cuts false positives. `EctoApiKeys.well_formed?/1`
  checks it.
- a test account, so they can create real keys to check the pattern against.
- the URL of the endpoint, here `https://myapp.com/github/secret-scanning`.

Register one pattern per prefix if you use several, for example `myapp_live`
and `myapp_test`.

## What GitHub gets back

Every request is answered with GitHub's feedback format, one entry per reported
token: `true_positive` for your keys (also already revoked or expired ones) and
`false_positive` for anything else.

```json
[
  {"token_raw": "myapp_live_...", "token_type": "myapp_api_key", "label": "true_positive"}
]
```

GitHub only reads it if you take part in their false positive feedback, which
you ask for by email too.

Bodies over 1 MB get a 413. GitHub may send many matches in one request;
raise the limit with `max_body:` if you expect more than a few thousand.
