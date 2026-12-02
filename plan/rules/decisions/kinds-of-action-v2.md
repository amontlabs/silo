# What kind each action is

| Kind | Meaning | Actions | Who may trigger it |
|---|---|---|---|
| granting | A computer can do something it could not just before. | allow, resume, start, fork, attach a secret, open a port or any other channel, grant an extension a tool (by installing it) | you, or a rule |
| destructive | It ends or erases something, and that cannot be undone. | stop, restore, drop, delete a secret | you, or a rule |
| protective | It grants nothing and destroys nothing. A wrong one costs only time. | alert, checkpoint, hold, deny, pause, detach a secret, close a network or any other channel | you, a rule, or a precaution |

Replaces `kinds-of-action`.

On 2 December 2026, polarzero agreed to file deleting a secret as destructive (its value is erased
and cannot be undone, matching `mvp-api-v2`) and to align the secret action names with the app and
engine (`attach a secret` and `detach a secret` instead of `give a secret` and `take back a
secret`).

The rest of the table stays as polarzero settled in `kinds-of-action`.

"Grant an extension a tool" is granting because an extension can then do what it could not just
before: read a record, show something in the app, or protect (`extension-tools`, in `extensions`).

The kinds of the other actions the design names are not decided: `kinds-of-other-actions`. How
a fork becomes main, and the kind of that action, are open in `going-back`: `fork-becomes-main`.

`every-action-has-a-kind` is checked by a table checked at compile time.
