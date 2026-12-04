# Audit finding consumption

Reference for `knap-mcp upgrade-candidates`, the read-only consumer boundary for extensible `boris-content-audit` findings.

## Ownership boundary

| Owner | Responsibility |
|---|---|
| `boris-content-audit` | Inspects source bytes, detects evidence, groups occurrences, evaluates rule-pack exceptions, and emits provenance. |
| `knap-mcp` | Maps emitted evidence to human-reviewable transformation candidates and later runs human-invoked transformation tools. |
| Capture Vector or a repository operator | Owns review state, enforcement, and the decision to mutate source. |

`upgrade-candidates` does not inspect the source tree. It does not count repeated text, infer companion relationships, match exception rules, call a model, or write source files. Those semantics belong to the audit engine or to a later explicit transformation command.

The existing `knap-mcp audit` command keeps its narrower role. It measures formatting density and collection policy for transformation planning. It is not canonical source-audit truth, and it must not grow duplicate detection, companion modeling, or rule-pack evaluation.

## Input artifacts

The command reads one findings artifact and an optional occurrence-group sidecar. Both are bounded to 64 MiB.

```sh
knap-mcp upgrade-candidates findings.json --occurrences occurrences.json --policy knap-policy.json
```

Use `-` as the findings path to read the findings artifact from standard input.

The envelopes follow the versioning convention already used by `boris-content-audit` reports. They are the minimum consumer contract until the upstream extensible-audit slices pin the canonical artifact names.

### Findings artifact

Required envelope:

```json
{
  "format_id": "boris-content-audit-findings",
  "schema_version": 1,
  "findings": []
}
```

The command preserves `tool`, `run`, and `rule_pack` in the output `source` object. Unknown extension keys are ignored. Consumed fields with the wrong type fail the input.

Each finding uses these fields:

| Field | Type | Use |
|---|---|---|
| `id` | string | Required stable finding identity. Duplicate ids fail the input. |
| `rule` | string or object | Rule identity. The object form may carry `id`, `module`, `digest`, `rationale`, and `blocking_intent`. |
| `rule_id` | string | Alternate flat rule id when `rule` is absent. |
| `evidence` | string or object | Evidence class. The object form reads `class` or `kind`. |
| `measurements` | object | Opaque audit measurements copied to the candidate. |
| `population` | object | Physical and logical population facts copied as constraints. |
| `exceptions` | array | Evaluated exception facts copied as constraints. |
| `occurrences` | array | Inline physical occurrences. |

Rule rationale is read from `finding.rule.rationale` first. If the finding omits rationale, `rule_pack.rules` may supply it either as an object keyed by rule id or as an array of objects with `id` and `rationale`.

### Occurrence shape

A precise occurrence is required for transformation planning:

```json
{
  "path": "content/haikus/hai-fref-0810-dsl.md",
  "record_id": "haikus/HAI-FREF-0810-DSL",
  "span": {
    "start": { "byte": 217, "line": 15, "column": 1 },
    "end": { "byte": 246, "line": 15, "column": 30 }
  }
}
```

`path` is repository-relative. Absolute paths, empty segments, `.`, `..`, and backslashes are rejected for candidate selection. `byte` is zero-based. `line` and `column` are one-based. The command copies the span unchanged, so a reviewer can navigate from candidate to source and back to the finding.

A finding with an occurrence that lacks this shape is skipped. The command never guesses a line or re-scans the file.

### Occurrence-group sidecar

Large audits can split physical occurrences into a sidecar:

```json
{
  "format_id": "boris-content-audit-occurrence-groups",
  "schema_version": 1,
  "groups": [
    {
      "finding_id": "filed/repeated-boilerplate/manual-stands-unchanged",
      "group_kind": "physical",
      "occurrences": []
    }
  ]
}
```

Inline occurrences and sidecar occurrences concatenate in evidence order. A group may carry `population` when the finding omits it. A sidecar group naming no finding is reported in `skipped`; it is not silently discarded.

### Exceptions

The audit engine evaluates exception rules before emission. The consumer reads only evaluated facts:

- `finding.exceptions` is copied into `constraints.exceptions`.
- An occurrence with `"excepted": true` is not an actionable location.
- Excepted occurrences are copied into `constraints.excepted_occurrences`.
- If every precise occurrence is excepted, the finding is skipped.

The command never matches exception ids, globs, or scopes on its own.

## Candidate mapping

Two evidence families become transformation candidates:

| Evidence | Candidate kind | Planning constraint |
|---|---|---|
| Repeated boilerplate, repeated sentences, repeated passages, or exact duplicates outside an explicit logical population | `review_repeated_boilerplate` | Review each exact span. Do not rewrite a reviewed exception. |
| Divergence inside an explicit companion population | `reconcile_companion_divergence` | Keep the logical population intact. Compare members before choosing any edit. |

Exact duplication inside an explicit logical population is not treated as boilerplate. Repetition alone is evidence, not proof of accidental duplication. Unknown rule and evidence combinations are reported in `skipped` rather than mapped by inference.

## Policy consumption

`--policy` loads the existing `knap-policy/1` collection policy. The mapper matches each actionable occurrence path to a collection after removing `run.content_root` from repository-relative paths. It copies these existing policy facts into the candidate:

- `score.min`, `score.max`, and `score.mean_min` constrain later upgrade decisions.
- non-default signal rules, including `forbid` and `cap`, constrain later layout changes.
- `voice.tones` and `voice.regions` constrain any later `knap_doc_voice` call.

Audit evidence can inform a human's future policy edit. The mapper does not derive policy bands, signal rules, or voice grants from evidence. That keeps detection in the audit engine, editorial policy in `knap-policy.json`, and transformation in explicit tools.

## Output worklist

Output schema is `knap-upgrade-worklist/1`. The document is deterministic for the same input and contains:

| Field | Meaning |
|---|---|
| `read_only` | Always `true`. |
| `source` | Audit tool, run, and rule-pack provenance copied from the input. |
| `summary` | Counts of findings, candidates, and skipped findings. |
| `candidates[].id` | Stable `uc-` id derived from the finding id. |
| `candidates[].trace` | Finding id, rule id, rule digest, module, and evidence class. |
| `candidates[].rationale` | Rule-pack rationale. |
| `candidates[].measurements` | Audit measurements copied unchanged. |
| `candidates[].population` | Physical and logical population facts copied unchanged. |
| `candidates[].locations` | Actionable precise occurrences. |
| `candidates[].constraints` | Read-only status, blocking intent, exceptions, population scope, and frozen byte classes. |
| `candidates[].transformation_hooks` | Tools a human may invoke later. Nothing runs during mapping. |
| `candidates[].policy` | Policy path and per-location collection facts, or `null`. |
| `skipped[]` | Findings or unmatched occurrence groups with the reason they produced no candidate. |

`blocking_intent` remains data. The value never blocks publication inside Content Upgrades. Enforcement belongs to Capture Vector or the repository operator.

## Filed example

The files [`knap-mcp/data/filed-audit-findings.sample.json`](../knap-mcp/data/filed-audit-findings.sample.json) and [`knap-mcp/data/filed-audit-occurrences.sample.json`](../knap-mcp/data/filed-audit-occurrences.sample.json) form a small Filed-shaped example. The repeated sentence and spans come from real records in `filed.fyi` at `4e70340`; the audit JSON is a hand-written contract fixture because the upstream extensible audit is still being built.

Run it offline:

```sh
cd knap-mcp
zig build
zig-out/bin/knap-mcp upgrade-candidates \
  data/filed-audit-findings.sample.json \
  --occurrences data/filed-audit-occurrences.sample.json \
  --policy policy/filed.json
```

Expected summary:

```json
{"findings":1,"candidates":1,"skipped":0}
```

The candidate traces `filed/repeated-boilerplate/manual-stands-unchanged` to three exact spans under `content/haikus/` and carries the `haikus` policy constraints. No source file is read or written.
