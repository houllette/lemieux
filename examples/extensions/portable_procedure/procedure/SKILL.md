---
name: preserve-records
description: Use to normalize records in a JSON array according to the project policy.
---

Load [the record policy](references/rules.json) with the `skill` tool now.
Use these arguments exactly.

```json
{"name":"preserve-records","file":"references/rules.json"}
```

The package is outside the workspace. Only the skill tool can read the policy.
Trim whitespace from each record and follow the policy for empty strings,
including strings that become empty after trimming. Keep the original order.
Use the write tool for the output file. This procedure grants no permissions.
