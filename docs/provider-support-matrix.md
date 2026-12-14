# Provider Support Matrix

Verified against the rclone v1.68.2 binary on 2026-12-10 (a
snapshot; OpenMount installs the latest rclone at setup time, so
backend counts drift with rclone releases). Evidence: `rclone help
backends` for the authoritative backend list, `rclone config create
<type> --non-interactive` for experimental verification, and
`Sources/OpenMountCore/Models/ProviderCatalog.swift` for the
wizard's actual provider list. Current-latest drift is documented
in the last section (v1.76.1, checked 2026-12-14).

## The finding

The README claims the wizard's actual experience: **5 providers**
covering 30+ services (the S3 provider alone covers 31
S3-compatible services via sub-providers) plus 56 more rclone
backends via manual rclone.conf configuration. Against `rclone help
backends`: 61 backend types total; 5 are in the wizard; 56 are not
(the Tier 2 tables below, which include the overlay and local
backends). 5 + 56 = 61: the README's numbers are the engine's real
capability, split honestly into wizard experience vs manual path.

Users who want Backblaze B2, Box, pCloud, Mega, WebDAV, or any other
non-wizard backend must manually edit OpenMount's rclone.conf (the
README FAQ documents this path).

## Tier 1: Wizard-supported (5 providers, ~40 distinct services)

| Wizard provider | rclone type | Auth | Services covered |
|---|---|---|---|
| Google Drive | `drive` | OAuth (browser) | 1 |
| OneDrive | `onedrive` | OAuth (browser) | 1 (personal + business) |
| Dropbox | `dropbox` | OAuth (browser) | 1 |
| S3 / S3-compatible | `s3` | Credentials (form) | 31 sub-providers: AWS, Cloudflare R2, DigitalOcean Spaces, Minio, Wasabi, Linode, Scaleway, Backblaze B2 (S3-compat mode), Alibaba OSS, Tencent COS, and 20 more |
| SFTP | `sftp` | Credentials (form) | Any SSH/SFTP server |

All 5 verified: `rclone config create` returns the expected state for
each (OAuth providers return an oauth-islocal state; credential
providers accept parameters directly).

## Tier 2: rclone supports, wizard does not offer (56 backends)

### OAuth backends (13 not in wizard - need browser sign-in flow)

| Backend | Service |
|---|---|
| box | Box |
| pcloud | pCloud |
| yandex | Yandex Disk |
| zoho | Zoho WorkDrive |
| jottacloud | Jottacloud |
| hidrive | HiDrive |
| mailru | Mail.ru Cloud |
| pikpak | PikPak |
| premiumizeme | premiumize.me |
| putio | Put.io |
| sharefile | Citrix ShareFile |
| sugarsync | SugarSync |
| gphotos | Google Photos |

### Credential backends (22 not in wizard - need form fields)

| Backend | Service |
|---|---|
| azureblob | Azure Blob Storage |
| azurefiles | Azure Files |
| b2 | Backblaze B2 (native API) |
| fichier | 1Fichier |
| ftp | FTP |
| gcs | Google Cloud Storage |
| gofile | Gofile |
| hdfs | Hadoop HDFS |
| http | HTTP |
| internetarchive | Internet Archive |
| koofr | Koofr |
| mega | Mega |
| opendrive | OpenDrive |
| oos | Oracle Cloud Object Storage |
| pixeldrain | Pixeldrain |
| protondrive | Proton Drive |
| qingstor | QingCloud |
| seafile | Seafile |
| smb | SMB / CIFS |
| storj | Storj |
| swift | OpenStack Swift |
| webdav | WebDAV |

(Plus 11 more niche credential backends: filefabric, filescom,
imagekit, linkbox, netstorage, quatrix, rclone, sia, tardigrade,
ulozto, uptobox)

### Overlay backends (8 - wrap other remotes, not standalone)

alias, cache, chunker, combine, compress, crypt, hasher, union.
(OpenMount already supports crypt as a per-drive overlay option.)

### Local/special (2)

local (disk), memory (RAM).

## Recommendation

The claim is fixed (v0.5.0, honest numbers). The remaining option is
to expand the wizard: each credential backend is additive
(ProviderCatalog design), and the highest-impact additions would be
B2, WebDAV, FTP, SMB, and Box. The evidence says the engine supports
far more than the wizard exposes; the wizard stays small on purpose
(quality over checkbox count).

## Drift since the verified snapshot (rclone v1.76.1, checked 2026-12-14)

`version.txt` serves v1.76.1 today, so fresh installs get a newer
engine than the per-backend verification above. Against
`rclone help backends` on the v1.76.1 binary: **72 backend types**
(61 at the snapshot): 12 added, 1 removed. Counts here are
list-verified, not service-verified: each added backend was checked
with `rclone config create <type> --non-interactive` on a scratch
config (the same lightweight evidence model as Tier 2).

Added (10 creatable non-interactively, 2 require interactive setup):

| Backend | Service | `config create` |
|---|---|---|
| archive | archive files (zip/tar) as remotes | creatable |
| cloudinary | Cloudinary | creatable |
| doi | DOI resolver | creatable |
| dosya | Dosya.dev | creatable |
| drime | Drime | creatable |
| filelu | FileLu | creatable |
| filen | Filen | creatable |
| huaweidrive | Huawei Drive | creatable |
| kdrive | kDrive (Iliad) | creatable |
| shade | Shade | creatable |
| iclouddrive | iCloud Drive | needs interactive setup |
| internxt | Internxt | needs interactive setup |

Removed: `uptobox` (still present and creatable in v1.68.2, the
verified snapshot above).

The README and release notes quote "56+ others" from the verified
snapshot; a current-rclone install carries 67 non-wizard backends.
None of the additions affect the wizard's 5 providers.
