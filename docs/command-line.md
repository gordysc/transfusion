# Command line

The same executable accepts commands for scripts. Run `./transfusion --help`
for all options. Use `--password` to prompt for a password on the terminal.
Keep passwords out of URLs and command arguments. CLI commands can overwrite
files without a confirmation prompt.

```sh
./transfusion ls sftp://alice@files.example.com
./transfusion --password ls sftp://alice@files.example.com
./transfusion mkdir sftp://alice@files.example.com/~/incoming
./transfusion put "June report.pdf" "sftp://alice@files.example.com/~/incoming/June report.pdf"
./transfusion get "sftp://alice@files.example.com/~/incoming/June report.pdf" ./copy.pdf
./transfusion -r put ./photos sftp://alice@files.example.com/~/photos
./transfusion -i ~/.ssh/work --known-hosts ~/.ssh/work_hosts ls sftp://alice@files.example.com:2222/
```

- A bare host selects the login directory. Use `/~/reports` for a path relative
  to that directory and `/reports` for an absolute path.
- SSH aliases work, including aliases configured for IPv6 hosts. Direct host
  and user names accept ASCII letters, digits, dots, underscores and hyphens.
- Quote paths containing spaces in your shell. Paths are literal, without URL
  decoding. Control characters and batch commands over 2,000 bytes are rejected.
- OpenSSH can overwrite existing files and leave partial files on failure.
  Create parent directories before uploading. Recursive transfers use OpenSSH's
  directory handling.
- Exit codes are `0` for success, `1` for transfer or I/O errors and `2` for
  invalid arguments. Listings go to stdout and status messages go to stderr.

## S3 commands

Use a complete object key for single files. For a recursive upload, the
contents of the local directory go directly under the requested prefix.

```sh
./transfusion --profile work --region us-west-2 ls s3://my-bucket/reports
./transfusion mkdir s3://my-bucket/incoming
./transfusion put report.pdf s3://my-bucket/incoming/report.pdf
./transfusion get s3://my-bucket/incoming/report.pdf ./copy.pdf
./transfusion -r put ./photos s3://my-bucket/photos
./transfusion -r get s3://my-bucket/photos ./restored
./transfusion --endpoint-url https://storage.example.org ls s3://my-bucket
```
