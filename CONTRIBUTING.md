# Contributing

Issues are welcome. Transfusion does not accept pull requests, and GitHub
only lets collaborators open them on this repository.

## Opening an issue

[Search the existing issues](https://github.com/gordysc/transfusion/issues?q=is%3Aissue)
first, then [open a new one](https://github.com/gordysc/transfusion/issues/new)
for a bug, a feature request or a question. The [roadmap](ROADMAP.md) lists
work that is already planned.

For a bug, include:

- What you did, what you expected and what happened instead.
- The exact error message, if there was one.
- Whether you used SFTP or S3, and the app or the command line.
- Your macOS version and the output of `blood --version`. Add the output of
  `ssh -V` for SFTP or `aws --version` for S3.

Issues are public. Remove passwords, keys, private hostnames and bucket names
before posting.

If you have a fix in mind, describe it in the issue instead of sending code.

## Forks

The [MIT license](LICENSE) lets you fork and change Transfusion for your own
use. The [development section](README.md#development) of the README covers
building and testing.
