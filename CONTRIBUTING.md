# Contributing

Issues and pull requests are welcome.

- **Bugs and ideas:** open an issue. For a bug, include your macOS version, how many displays you use, and what you did just before it happened. Attach `~/Library/Logs/Splits/latest.txt` (or a copy from the menu's Save Diagnostics…) taken straight after the problem; it holds no window titles.
- **Pull requests:** fork, branch from `main`, and open a pull request. Keep each one to a single change, and describe the reason for it, not only what it does.
- **Merging:** only the maintainers merge to `main`, after review. Nothing lands without it.

## Build and test

```bash
scripts/make-signing-cert.sh   # once
scripts/build-app.sh
scripts/test.sh
```

New behaviour comes with a test in `Sources/Splits/SelfTest.swift`. Run the test suite before you open a pull request.

By contributing you agree that your work is released under the Apache License 2.0, the same as the rest of the project.
