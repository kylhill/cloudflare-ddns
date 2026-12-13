# Agent instructions

Keep the updater simple, low-resource, and least-privilege. Prefer deletion
and native shell tools over new wrappers. Source owns defaults; document
only safety contracts and actionable procedures. Use temporary checks for
ordinary edits and keep permanent fixtures for consequential failures.

Run the [offline checks](README.md#documentation) after code changes. Never test
against production DNS or real credentials. Preserve exact-record ownership,
the lock, private credentials, fail-closed planning, and the non-retried batch.
Deployment and scheduling belong to the operator.
