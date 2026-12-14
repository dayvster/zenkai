# System command icons

The icons of the lock, sleep, log out, restart, shut down and empty trash rows in
the search. They are embedded into zenkai at build time, so replace a file and
rebuild; no code changes are needed as long as the file name stays the same.

| File | Used for |
| --- | --- |
| `lock.svg` | Lock screen |
| `sleep.svg` | Sleep |
| `log-out.svg` | Log out |
| `restart.svg` | Restart |
| `shut-down.svg` | Shut down |
| `empty-trash.svg` | Empty trash / Empty Recycle Bin |

Use a `viewBox="0 0 24 24"`. `currentColor` (or `inherit`) follows the theme's
text color, and the highlighted text color on the selected row; any other color
is drawn as written. An empty file falls back to the icon theme's
`system-lock-screen`, `system-suspend`, `system-log-out`, `system-reboot`,
`system-shutdown` or `user-trash-full`.
