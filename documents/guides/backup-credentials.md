---
title: Backup storage (Wasabi, Cloudflare R2, Amazon S3)
description: Connect the bucket your database backups go to. Choose the service, paste a key pair, and Conductor tests it before any backup uses it.
order: 8
---

# Backup storage

Backups go from your server straight to a bucket you own. You need two things: a
**private bucket**, and an **access key pair** that can list it and read, write and delete
objects in it.

**Credentials → Connect storage**, then choose a service. Conductor fills in the address,
saves the connection and tests it at once: it writes a small file, reads it back, lists it
and deletes it. A connection that fails is kept so you can fix it, and no backup uses it
until it passes.

## Which one

| | Good to know |
|---|---|
| **Wasabi** | On pay-as-you-go, every file is billed for at least 90 days and the account for at least 1 TB a month |
| **Cloudflare R2** | No charge for downloads, so a restore costs nothing extra |
| **Amazon S3** | Downloads out of AWS are charged |

Backblaze B2, DigitalOcean Spaces and any other service that speaks the S3 API work too. A
service on your own private network can be used only on a self-hosted Conductor.

## Wasabi

1. Create a bucket. Note its **region**.
2. **Access Keys → Create Access Key**, for a user limited to this bucket.
3. In Conductor, choose Wasabi and the same region, and paste the pair.

## Amazon S3

1. Create a bucket with public access blocked. Note its **region**.
2. In IAM, create a user with this policy and an access key for it:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::YOUR-BUCKET" },
    { "Effect": "Allow", "Action": ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::YOUR-BUCKET/*" }
  ]
}
```

3. In Conductor, choose Amazon S3 and the same region, and paste the pair.

## Cloudflare R2

1. Create a bucket. If you choose a **jurisdiction** (such as the EU) for it, choose the same
   one in Conductor: such a bucket answers at its own address only.
2. **R2 → Manage API tokens → Create API token**, with **Object Read & Write**, for this
   bucket only. If you limit it to certain IP addresses, allow your servers' (they upload)
   and Conductor's (it runs the test).
3. Copy the **Access Key ID** and **Secret Access Key** at the bottom of the page.
4. In Conductor, choose Cloudflare R2 and paste the pair and your **Account ID**.

Cloudflare shows two different things on that page:

| What you see | What it is | Use it for backups? |
|---|---|---|
| **Token value** | A token for Cloudflare's own API | **No** |
| **Access Key ID** + **Secret Access Key** | An S3 key pair | **Yes** |

## Then

**Backups → Protect** gives every app without a backup a nightly one, kept for 14 days. On a
backup's page, **Run now** makes one at once and **Test a restore** proves it.

Leaving the key fields blank when you edit a connection keeps the stored ones. To move to
another bucket, connect it and choose it on each backup; the old dumps stay where they are.

## Why Conductor doesn't mint keys

Creating an R2 access key requires a Cloudflare token with **User API Tokens:
Edit** — a credential that can create credentials. Conductor holding that would
mean a compromise of Conductor becomes a durable compromise of the whole
Cloudflare account, with attacker-issued keys that outlive the intrusion and no
audit trail outside the system you would be investigating.

So the line is: **Conductor creates resources; humans mint credentials.** A
bucket carries no authority, so Conductor creates buckets. A key is authority,
so a person issues it and hands it over.

## Troubleshooting

| Symptom | Cause |
|---|---|
| "does not know this access key ID" | On R2, the token value was pasted instead of the pair below it |
| "There is no bucket named …" | It was never created, or is in another region, account or jurisdiction |
| `aws: command not found` | The AWS CLI is missing on the **app server** — the upload runs there, not on the Conductor host |
| "These keys may not …" | The key is limited to other buckets, or may not list or delete |
| Dump uploads but restore verification fails | The dump is truncated or corrupt — the backup was never usable; treat as a failure |

## Know that it restores

A backup that uploaded is not yet a backup that works. On the backup's page, **Test a restore**
loads the latest dump into an empty, throwaway Postgres on the app's server, counts what came back
and removes it. It never touches the app's database. An agent does it with
`conductor_database action=backup_verify` and reads the answer in `backup_config`. Conductor also
tests one backup every night, the longest untested first.

## Bring a backup back

On the backup's page, an owner presses **Restore** next to a dump and types the app's name. Conductor
then:

1. rebuilds the dump in an empty, throwaway Postgres on the server and checks it, while the app runs on;
2. copies the app's database from there next to the live one;
3. switches the two in one step and restarts the app, which runs any migrations made since the dump.

If anything fails before step 3, the live database has not been changed. The database it replaced is
kept, so **Switch back** undoes a restore. **Delete the copy** frees its disk space.

Know before you start:

- It needs free disk space for two more copies of the database, and refuses without it.
- What visitors save while it runs stays in the kept copy.
- Only the app's main database is replaced. Queue, cache and cable databases stay as they are, and so
  do uploaded files.
- It works for an app with its own Postgres that Conductor made. For a shared or external database, use
  the way below.

### By hand

Restore the dump into an **empty** Postgres. A dump of an app's own Postgres holds every database and
role in it:

```bash
gunzip -c <dump>.sql.gz | docker exec -i app-<id>-db psql -U conductor -d postgres   # writes to that Postgres
```
