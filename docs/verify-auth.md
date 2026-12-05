# Verify Gmail grants

`verify-auth` checks the Gmail profiles for the configured Primary mailbox and
Secondary mailbox. It requires separate grants with exactly
`https://www.googleapis.com/auth/gmail.metadata` for the Primary mailbox and
`https://www.googleapis.com/auth/gmail.modify` for the Secondary mailbox.
It uses two profile reads and reports the configured accounts on success.

```sh
swift build
.build/debug/mailbox-relay --config /path/to/relay.json verify-auth
```

Run the CLI integration tests with Python 3.10 or newer from the repository root.

```sh
python3 -B -m unittest discover -s Tests/Integration
```

The tests start fake Gmail on a loopback port and generate a temporary
configuration. This is an example of the generated format.

```json
{
  "primaryEmail": "primary@example.test",
  "secondaryEmail": "secondary@example.test",
  "fixture": {
    "baseURL": "http://127.0.0.1:8080",
    "primary": {
      "accessToken": "primary-fixture-token",
      "scopes": ["https://www.googleapis.com/auth/gmail.metadata"]
    },
    "secondary": {
      "accessToken": "secondary-fixture-token",
      "scopes": ["https://www.googleapis.com/auth/gmail.modify"]
    }
  }
}
```

Use invented tokens in fixtures. The CLI accepts a numeric loopback HTTP origin
with an explicit port and refuses HTTP redirects. Live authentication requires
the deployment credential provider and keeps refresh tokens in the System Keychain.
