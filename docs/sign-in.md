# Sign-in

People can sign in to the web UI through an OpenID Connect provider: Google, Microsoft
Entra ID, Okta, Keycloak, Dex, Authentik or any other provider that publishes a discovery
document. GitHub accounts work through a provider that speaks OpenID Connect for them, such as
Dex. API tokens stay as they are: workers, CI and scripts keep using them, and the login
form still takes a token.

A person's access is two admin decisions, both audited:

1. **The identity map** says which deck subject the provider's `sub` is:
   `deck identity map oidc:<sub> alice`. A `sub` is unique only at its provider, so deck
   stores the mapping as `oidc:<issuer>#<sub>` under the configured issuer, and refuses a
   mapping that names another issuer. If the server moves to another issuer, the old
   mappings no longer let anyone in. This is the same map that matches commit authors and
   GitHub pushers, so deck knows that `alice` the approver is also `alice` the author.
2. **A grant** gives that subject a role: `deck user grant alice --role writer --stacks 'app-*'`.

Without both, deck refuses the sign-in. Its message names the `sub` and the commands an
admin runs. Signing in at the provider is never enough to get in.

## Setting it up

Register deck with the provider as a confidential web client. Use the authorization code
flow, and set the redirect URI to `<public-url>/ui/oidc/callback`. Then:

```sh
deck server --public-url https://deck.example.com \
  --oidc-issuer https://accounts.example.com \
  --oidc-client-id deck --oidc-client-secret-file oidc.secret ...
```

| Flag | Environment | Meaning |
| --- | --- | --- |
| `--oidc-issuer URL` | `DECK_OIDC_ISSUER` | the issuer, exactly as the provider names itself in its tokens (https; http only to a loopback address) |
| `--oidc-client-id ID` | `DECK_OIDC_CLIENT_ID` | deck's client id at the provider |
| `--oidc-client-secret-file F` | `DECK_OIDC_CLIENT_SECRET` | the client secret |
| `--oidc-scopes S` | | the scopes to ask for (default `openid email profile`; must include `openid`) |
| `--oidc-label TEXT` | | the button's text: "Sign in with TEXT" (default "single sign-on") |
| `--oidc-api-tokens` | | also accept the provider's ID tokens for deck as API bearer tokens |

`--public-url` is required, because the provider sends people back to it. deck fetches
`<issuer>/.well-known/openid-configuration` once an hour and the keys once every five
minutes. It fetches the keys sooner when a token names a key deck has not seen, but at most
once every ten seconds. Only one fetch runs at a time, and a failed one is remembered for
ten seconds, so a provider that is down does not slow every page. The connections are made like every other outgoing connection
([Notifications](notifications.md)): certificates are checked against the system's roots or
`--outbound-ca`, and redirects are not followed.

## Letting people in

The first sign-in tells the person their `sub`, for example
`You signed in as oidc:248289761001 (alice@example.com), but oidc:248289761001 is not mapped
to a deck subject`. They pass that on to an admin, who runs:

```sh
deck identity map oidc:248289761001 alice
deck user grant alice --role writer --stacks 'app-*,network'
deck user list
```

The roles are the token roles ([Server and workers](server.md#roles-and-tokens)): admin;
writer, limited to the pipelines its `--stacks` globs match; and reader. People cannot be
workers. Running `deck user grant` again changes the person's role.

`sub` is the stable identifier. An email address can be reused or changed, so deck never
keys anything on it; deck only shows and audits it.

## Taking access away

```sh
deck user revoke alice               # takes the role away
deck identity unmap oidc:248289761001
```

`deck identity list` shows the full key, `oidc:https://accounts.example.com#248289761001`;
`map` and `unmap` take either form. Mappings made before deck 0.3.0 (`oidc:<sub>`) move
to the configured issuer when the server starts, and their people sign in again.

Either one ends the person's sessions at once. deck checks the mapping and the grant on
every request, not only at sign-in. Removing the person at the provider stops new
sign-ins, but an open deck session lasts its 12 hours unless you also revoke it here.

## ID tokens for the API

With `--oidc-api-tokens`, a bearer token that is an ID token issued by the provider to deck's
client works on the API, within the person's role. This suits a CLI wrapper that runs the
provider's device or loopback flow. deck checks the token exactly as it checks one at sign-in,
except the nonce, so the token lasts as long as the provider made it last (often an hour).
Anyone who holds the token can use it until then, so keep it as secret as an API token.
Without the flag, the API takes only deck tokens.

## What deck checks

The sign-in uses the authorization code flow with PKCE (S256). Its state is a random value,
sealed with the nonce and the PKCE verifier into a cookie that lasts ten minutes
(`deck_oidc`, HttpOnly, SameSite=Lax; under TLS `__Host-deck_oidc` with `Path=/`, otherwise
`Path=/ui/oidc`). Starting a sign-in stores nothing on the server. The state can be used
once: deck remembers the states of callbacks it took until their cookies expire. deck trades the code for
tokens with the client secret (HTTP Basic). Then it verifies the ID token:

- a signature by one of the provider's published keys, RS256 (at least 2048 bits) or
  ES256 (P-256), whose type and algorithm match the token's header. `none`, HMAC and
  everything else are refused, and so is a header with `crit`.
- `iss` equal to the issuer, `aud` naming deck's client, and `azp` naming it when it is
  set or when there are several audiences.
- `exp` and `iat` present, `nbf` checked, with 60 seconds of clock skew.
- the `nonce` of this sign-in, compared in constant time.
- a `sub` of printable ASCII (at most 255 characters).

The token's header and claims must be JSON objects with no key twice. Every refused sign-in
is audited as `ui_login` with outcome `denied` and the reason.

[Security model](../SECURITY.md#sign-in-openid-connect) has the threat model.
