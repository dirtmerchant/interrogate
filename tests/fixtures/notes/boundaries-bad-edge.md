# Boundaries

app/api imports app/db (app/api/users.py:1, measured in .interrogate/metrics/imports.tsv:2).

<!-- findings-index: edges -->
| from | to | example | measured |
| :- | :- | :- | :- |
| app/api | app/db | app/api/users.py:4 | yes |

<!-- findings-index: cycles -->
| modules |
| :- |
| none |

<!-- findings-index: violations -->
| from | to | location | kind |
| :- | :- | :- | :- |
