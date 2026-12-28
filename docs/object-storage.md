# Object storage

Choose **Connect…** on macOS or **Storage** on Omarchy and open **Provider**. Pick a
provider, enter an existing bucket or container and optionally a prefix,
such as `photos/2026`. On macOS choose **Save server** before connecting, then select the saved
entry from either location menu. On Omarchy connect first, then save. Saved connections store the
provider, location and configuration names. Keep secrets in the external
credential tools described below.

## S3-compatible providers

Install AWS CLI v2 with `brew install awscli`. Create a separate profile
for each service with `aws configure --profile NAME` and enter that
provider's access key and secret at the prompts. Use the profile name in
Transfusion. Choose the region of the existing bucket. The form previews
the endpoint as you enter the region or Cloudflare account ID.

| Provider | Setup |
| --- | --- |
| Backblaze B2 | Use the S3-compatible API with an application key ID and application key. Copy the region from the bucket endpoint, for example `us-west-004`. |
| DreamObjects | Use the S3 keys for the bucket owner. The default [DreamObjects cluster](https://help.dreamhost.com/hc/en-us/articles/32254965300372-DreamObjects-cluster-overview) is `s3.us-east-005.dream.io`. |
| Cloudflare R2 | Use S3 API credentials and the 32-character account ID. The signing region is `auto`. |
| DigitalOcean Spaces | Use a Spaces key and the datacenter slug, such as `nyc3`. |
| Wasabi | Use the bucket region for both the hostname and signing region. |
| MinIO and RustFS | Enter the HTTPS S3 API URL including its port. The region defaults to `us-east-1`. Plain HTTP is limited to `127.0.0.1` with an explicit port. |

Replace the example profiles, buckets and account ID with your own.

```sh
./transfusion --provider b2 --profile backups --region us-west-004 ls s3://photos
./transfusion --provider dreamobjects --profile dream ls s3://photos
./transfusion --provider r2 --profile edge --account 0123456789abcdef0123456789abcdef ls s3://photos
./transfusion --provider spaces --profile spaces --region nyc3 ls s3://photos
./transfusion --provider wasabi --profile archive --region eu-central-1 ls s3://photos
./transfusion --provider minio --profile lab --endpoint-url https://store.example.org:9000 ls s3://photos
./transfusion --provider rustfs --profile local --endpoint-url http://127.0.0.1:9000 ls s3://transfusion
```

For the repository's local RustFS service, run `make rustfs/up`.
The last example uses a profile named `local` with the Docker access key
`transfusion` and secret `transfusion-local`. The existing `--rustfs` shortcut
supplies these automatically and reads the published port.

## Azure Blob, OpenStack Swift and Rackspace Cloud Files

Install rclone with `brew install rclone` and run `rclone config`. Create a
named remote for each storage account. Use letters, numbers, hyphens or
underscores for names. The examples use `azurework`, `research` and `cloudfiles`.
Use **rclone remote** in the form or `--profile` on the command line.
Use a remote that works without an interactive password prompt.

- **Azure Blob** uses rclone's `azureblob` backend. Configure the storage
  account and its credentials or a scoped SAS URL in rclone. Enter the
  container name in Transfusion.
- **OpenStack Swift** uses the `swift` backend. Configure the Keystone
  authentication URL, user, credentials and domains for your deployment.
  Choose a project by name and a region or use the remote's defaults.
  If the remote specifies a tenant ID, configure the correct ID in rclone.
- **Rackspace Cloud Files** uses the `swift` backend. Choose the Rackspace
  identity endpoint in rclone and configure the account username and API
  key. Select the region hosting the container, for example `DFW`.

```sh
./transfusion --profile azurework ls azure://photos
./transfusion --profile research --project lab --region RegionOne ls swift://photos/2026
./transfusion --profile cloudfiles --region DFW ls rackspace://photos
./transfusion --profile azurework put image.jpg azure://photos/2026/image.jpg
./transfusion --profile azurework get azure://photos/2026/image.jpg copy.jpg
```

These providers use the same `ls`, `put`, `get` and recursive `-r` options.
Azure supports folder markers. Swift and Rackspace display prefixes as
folders and cannot retain empty directories. Upload a populated folder
to create a prefix. If a request is denied, verify the remote with
`rclone lsd REMOTE:CONTAINER` and check list, read and write permissions.
