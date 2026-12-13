# Pipelines, gates and approvals

A run of a pipeline separates **unapproved preparation** from **gated execution** that waits
for people. For a dam stack the plan is `dam plan` and the apply is `dam apply` of exactly
that plan. For a recipe pipeline, steps before the first **gate** (`approve` step) run first,
and each gate pauses the run with SHA-256-bound artifacts until approved; recipes with several
`approve` steps (for example staging → approve → production → approve) pause and collect
approvals at **each gate in order**.

## Recipe pipelines

> **Set `protected_steps` when you create a pipeline.** A new pipeline's first run has no
> trusted baseline: its gate comes from the commit's own recipe alone, so a first push
> without an approve step would run every step unapproved. `--protect '*'` (or the steps
> that deploy) makes the first run wait too.

```sh
deck pipeline create app --repo https://github.com/acme/app.git --recipe release --protect release/ship
deck runs trigger app --arg prod
```

A pipeline with `recipe` runs that recipe of the `deck.dcf` in its path, at the run's commit,
with the run's arguments (`--arg`, the API's or generic webhook's `args` list: argv, never
pasted into `sh` code unless the recipe sets `interpolate_args`). The worker flattens the
recipe and its deps into steps and places the gate.

- Arguments come from `--arg`, the API's `args`, a generic webhook's `args`, or the UI's
  trigger form. When the recipe types its arguments ([typed
  arguments](recipes.md#typed-arguments)), the form shows a field of each type, and the server
  refuses a trigger whose values do not fit. What the server knows of the parameters is
  what the last tracked run reported (from the recipe at its commit); the worker checks the
  arguments again against the recipe at each run's own commit and fails the run before any
  step when they do not fit.
- Steps before the gate run in the first phase. Their `artifacts`, and the plan files of
  `dam` steps, are bundled with a manifest (the canonical text of every step, hashed) and
  stored with the run under its SHA-256.
- The run waits at `unconfirmed` for the larger of the gate's `approvals` and the pipeline's
  `required_approvals`, under the same self-approval and identity-map rules as dam runs.
- After approval, the worker checks out the same commit, checks the bundle's hash, checks the
  recipe still flattens to the approved steps, restores the artifacts and runs the steps up to
  the next gate (or to completion). When another `approve` step follows, the run bundles its
  updated artifacts and pauses again at `unconfirmed` for that gate's own distinct approvals
  (shown as `gate N of M` in `deck runs show` and the web UI). A recipe without any gate
  finishes in one phase.
- Proposed runs (pull requests) run only the steps before the gate, on the proposed pool
  with `plan_safe` secrets. Drift runs run the steps before the gate; a step that exits with
  its `changes_exit_code` marks the pipeline drifted (and, with `drift_remediate`, queues a
  tracked run).
- `dam` steps run dam with the pipeline's policies, as dam stacks do: `plan` saves a plan
  that a later `apply` step of the same stack applies.

## Placing the gate

The gate is placed before any of the commit's code runs, and a commit can add gates but never
remove, move or weaken one, in one commit or over several:

1. Start at the commit's own first `approve` step (or after the last step when it has none).
2. The trusted sources are the recipe at the pipeline's last applied commit and the recipe
   at the head of the tracked branch. When any of them has a gate (an approve step or a
   protected step), the run waits for approval whatever its own recipe says, and may run
   steps before approval only while they match, one for one, the steps that source runs
   before its gate.
3. `protected_steps` (`"*"`, `"recipe"` or `"recipe/step"`, set by an admin) move the gate
   before the first matching step.
4. The approvals needed are the most any source asks for, and at least the pipeline's
   `required_approvals` and one.

No command of the commit's runs while the gate is placed, so deps and argument defaults
cannot use `sh` vars on a server. [The security model](../SECURITY.md#recipe-pipelines-the-gate)
has the full rule, how artifacts are bound to the approval, and what the gate does not cover:
steps before the gate run the commit's code with the pipeline's secrets.

## Approvals

A tracked run stops at `unconfirmed` after planning. It needs `required_approvals` approvals
from distinct people with the admin role or the writer role for that pipeline; one rejection
discards it.

```sh
deck runs show run-0123abcd             # plan summary, policy result, artifact SHA-256
deck runs plan run-0123abcd --out plan.json
deck runs approve run-0123abcd --note "reviewed"
deck runs reject run-0123abcd --note "not now"
```

### Nobody approves their own change

Approval is refused to the subject that triggered the run and, for tracked runs, to anyone
mapped to a pusher, author or committer of the commits between the last applied commit and
the planned one, whatever triggered the run (the worker reports them from `git log`; GitHub
pushers come from push deliveries). People are matched only through an admin-managed
identity map:

```sh
deck identity map github:mallory mallory@corp               # a GitHub login
deck identity map email:mallory@corp.example mallory@corp   # a commit author or committer
deck identity list
deck identity unmap github:mallory
```

An approval fails closed, naming the identity, while any pusher or author of the range has
no mapping, unless the pipeline sets `allow_unmapped_authors`. `allow_self_approval` turns
the whole check off for a pipeline. Discarding a run and triggering it again does not
launder who wrote it: the rule follows the commits, not the run.

### Autodeploy

With `autodeploy` on, a tracked run whose plan passed policy with no warnings goes straight
to `confirmed`. Destroy runs always need approval.

## Policy

Two sources, used together:

- `policy` is DCF an admin sets in deck (`--policy-local FILE`); people who can only push to
  the repository cannot change it.
- `policy_file` is a path in the repository, read from the head of the pipeline's tracked
  branch, never from the run's commit, so a pull request cannot weaken the policy it is
  checked against.

The worker runs `dam policy check --plan` on the saved plan (for a project,
`dam project plan --policy ... --policy-json`). A deny fails the run before anyone can
approve it; warnings are shown and stop autodeploy.

## Exactly the reviewed plan

- **Plan facts from the artifact.** Whether a plan changes anything, its summary and the
  actions shown to reviewers are read by the server from the stored `dam-plan/v2` file, and
  policy counts from the report's violations, not taken from the worker's word.
- **The same plan.** The plan file is stored with the run (SHA-256 shown in the UI and
  `deck runs show`). The apply checks out the same commit, verifies the plan's hash and runs
  `dam apply plan.json`; dam refuses a plan whose live state changed since it was made.
- **Changed base.** Changing a pipeline's settings after a run was planned fails that run at
  approval or before apply; trigger a new run to plan again.
- **Rollbacks.** A tracked run's commit must descend from the last applied commit. An admin
  can apply an older commit with `deck runs trigger NAME --rollback --commit SHA`; the run is
  marked in the UI and audited.

## Drift

A pipeline's `drift_schedule` (5-field cron, UTC) queues drift runs of the last applied
commit; `deck runs trigger NAME --type drift` queues one by hand. A dam stack drifts when
its plan has changes; a recipe pipeline when a step before the gate exits with its
`changes_exit_code`. The pipeline is then marked drifted in the UI and the audit log and,
with `drift_remediate`, a tracked run is queued, pinned to the branch head the drift run saw.

## Dependencies

A pipeline can run after others: `deck pipeline update web --after app,db` (or `after` in
the API) queues a tracked run of `web` whenever a tracked run of `app` or `db` applies a
change. A run that changed nothing, a proposed run, a drift run and a failed one set
nothing off. Only admins set `after`; a list that would make a cycle is refused with the
cycle named (`app -> web -> app`), and a pipeline that others run after cannot be deleted
until they drop it.

The downstream run is an ordinary tracked run of the head of its own branch: it plans,
waits for its own approvals and gates, and its trigger is `upstream`. Its author is the
upstream run's author, so whoever caused the change upstream cannot approve what it sets off
downstream either (unless the downstream pipeline allows self-approval).

### Outputs

A recipe pipeline's tracked run hands values on by writing `NAME=value` lines to the file
named by `DECK_OUTPUT`:

```dcf
recipes {
  release {
    sh = """
      ./build.sh
      echo "IMAGE=registry.example.com/app:$(git rev-parse --short HEAD)" >> "$DECK_OUTPUT"
      """
  }
}
```

The run below it gets them as `DECK_IN_<NAME>`, with `DECK_UPSTREAM` (the upstream
pipeline), `DECK_UPSTREAM_RUN` and `DECK_UPSTREAM_SHA`. Names are letters, digits and `_`
(not starting with a digit), at most 64 of them, values at most 4 KiB on one line; other
lines are skipped with a note in the log. A gated recipe can write outputs before and after
its gate; later values win. `deck runs show` and the UI show a run's outputs and inputs.

Outputs are not secrets: they are stored in the clear and shown to anyone who can read the
run. The worker replaces any of the job's secret values in them with `[redacted]`, as in
logs. Pass secrets to the downstream pipeline as its own secrets instead.
