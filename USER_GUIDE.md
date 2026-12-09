# GCS Bucket Mounting Tool — User Guide (v2.3.4)

Welcome to the **GCS Bucket Mounting Tool** (`GCS_Manager.exe` / `gcs_mount.ps1`). This guide provides a step-by-step walkthrough for setting up, authenticating, mounting Google Cloud Storage (GCS) buckets as Windows drive letters, and tuning every performance and network option.

> **Note:** All examples and screenshots in this guide use placeholder accounts, project IDs, and bucket names (such as `alex.morgan@example-org.com`, `acme-cloud-sandbox-01`, and `demo-media-archive`).

---

## 1. Prerequisites

Before launching the tool, make sure the following are installed on your Windows machine:

1. **WinFsp** (Windows File System Proxy) — provides the virtual filesystem driver that exposes cloud buckets as Windows drive letters.
2. **Rclone (`rclone.exe`)** — handles Google Cloud authentication, VFS caching, and multi-threaded data transfers.
3. **Google Cloud CLI (`gcloud`)** — used in the background to keep Cloud Console empty-folder records aligned when you delete folders from Explorer.
4. **Google Cloud Permissions** — your Google account needs read/write permissions for the target GCS buckets.

> **Tip:** If `rclone.exe` and WinFsp are already in your Windows `PATH`, you do not need to enter their folder paths in Global Settings.

---

## 2. Launching the Application

* **Packaged Executable (Recommended):** Double-click `GCS_Manager.exe` in the application root folder.
* **PowerShell Script:**
  ```powershell
  powershell.exe -ExecutionPolicy Bypass -File .\gcs_mount.ps1
  ```
* **Minimizing:** Minimizing the main window keeps it accessible in the Windows taskbar.

---

## 3. Main Window Overview

![GCS Bucket Mounting Tool Main Window](docs/images/main-window.png)

The interface is divided into two areas:

* **Left Sidebar (`Configured Drives`):**
  * Displays each saved bucket profile with its drive letter, bucket name, a live status pill (**Mounted** in green or **Disconnected** in gray), and tags (**Auto** for login auto-mount).
  * **Open Drive / Preload:** Opens the selected mounted drive in Windows File Explorer, or opens the **Preload Folders** modal to warm directory listings and cache files locally in parallel.
  * **Connect / Disconnect:** Mounts or unmounts the selected drive without deleting its saved profile.
  * **Settings / User Guide:** Opens Global Settings or the built-in 5-tab **Interactive User Guide** (Quick Start Tutorial, Features, Performance Tuning, Custom OAuth via NMFS Portal, and Troubleshooting).
* **Right Panel (`Connection Settings`):**
  * **Sign In / Re-Authenticate:** Connects your Google Cloud account via OAuth.
  * **New Drive / Delete:** Clears the form to create a new drive profile, or deletes the currently loaded profile.
  * **Drive Form:** Configure Project ID, Bucket Name, Drive Letter, and Auto-mount, plus a quick **Open Guide** banner at the bottom.

---

## 4. Step-by-Step Tutorial

### Step 1: Verify Paths & Cache (First-Time Setup)
1. Click **Global Settings** in the bottom-left corner of the sidebar.
2. If `rclone.exe` or WinFsp is not in your system `PATH`, click **Browse** next to **Rclone Folder Path** (e.g., `C:\Tools\rclone`) and **WinFSP Bin Path** (e.g., `C:\Program Files (x86)\WinFsp\bin`).
3. Confirm **Cache Directory** points to a drive with sufficient free space (an SSD such as `C:\RcloneCache` is recommended), then click **Save Settings**.

### Step 2: Sign In to Google Cloud
1. Click **Sign In to Google Cloud** in the top card of the Connection Settings panel.
2. A browser window will open asking you to authorize Rclone with your Google account (e.g., `alex.morgan@example-org.com`).
3. Once approved, return to the app. The status banner turns green (`[OK] Signed in as: alex.morgan@example-org.com`) and unlocks the drive configuration form.

### Step 3: Add and Mount Your First Bucket
1. *(Optional)* Enter your GCP **Project ID** (for example, `acme-cloud-sandbox-01`) and click **Fetch Buckets** to populate the **Bucket Name** dropdown. If you already know the bucket name, you can type it directly into **Bucket Name (Required)** (e.g., `demo-media-archive`) and leave Project ID blank.
2. Choose an available **Drive Letter** (e.g., `Z:`).
3. *(Optional)* Check **Auto-mount this drive at Windows login** if you want Windows to mount it automatically on startup.
4. Click **Save and Mount**.
5. Within a couple of seconds, the drive card in **Configured Drives** switches to **Mounted** (green pill). Click **Open Drive** to browse `Z:\` like a normal Windows drive.

### Step 4: Preload & Cache Folders for Faster Access

![Preload Folders Modal](docs/images/preload-folders.png)

Use **Preload** when you need to open folders containing many small files or video files in external software (without waiting on sequential Explorer reads):
1. In **Configured Drives**, single-click a **Mounted** drive (green pill).
2. Click **Preload Folders** in the left sidebar (below **Open in Explorer**).
3. Click **Add Folder...**, browse to a folder inside that mounted drive (for example, `X:\my-dataset`), and click **OK**. Repeat to queue additional folders, or use **Remove Selected** / **Clear All** to adjust the list. Your selected folders, exclusions, and filter options are **saved automatically** per drive in `settings_multi.json` until you remove or clear them.
4. *(Optional)* Adjust **Max File Size (MB)** (default **`10` MB**): files larger than this limit are skipped automatically—ideal for caching all CSV/JSON metadata across subfolders while skipping multi-hundred-MB video files. Leave **Preload MP4 headers (smart 64 KB head/tail)** checked to warm the first 64 KB of skipped `.mp4` files (and only read the trailing 64 KB if the MP4 `moov` atom is not at the start). Files already present in `C:\RcloneCache` are skipped automatically. Set **`0`** to cache all files regardless of size. You can also uncheck **Include subfolders** to cache only top-level files, or use **Add Exclude...** under **Exclude Folders (Optional)** to skip specific subfolders.
5. Click **Start Preload**. The tool shows live non-blocking progress across 3 phases (`[1/3]` directory refresh, `[2/3]` file scan with live counts, and `[3/3]` 32-stream parallel download with MB/s speed, current file, and elapsed time):
   * Refresh and warm the directory listings in memory (`vfs/refresh`).
   * Warn you if the total size of the selected folders exceeds your configured **Max Cache Storage Size (GB)** in Global Settings.
   * Download all files in the selected folders into your local cache directory (default `C:\RcloneCache`) using up to 16 parallel streams while showing live file/MB progress.
5. Click **Cancel** at any time to stop early, or **Close** once caching finishes. Subsequent opens in your software will read directly from your local SSD cache.

### Step 5: Edit, Disconnect, or Reconnect a Drive
* **Connect / Disconnect:** Single-click a drive card in the sidebar, then click **Connect** or **Disconnect**.
* **Edit an existing drive:** **Double-click** any drive card in the sidebar to load its profile into the right panel. Make your changes and click **Update and Mount** (or **Update and Restart Mount** if it is currently active).
* **Delete a drive:** Double-click the drive card to load it, then click **Delete** in the top-right.

---

## 5. Detailed Reference: Global Settings

Click **Global Settings** to configure paths, caching, transfer concurrency, network behavior, read optimizations, and optional custom OAuth credentials:

* **Google Drive API - Custom OAuth Client (Optional):** Shown at the very top of Global Settings. Enter a custom **Client ID** and **Client Secret** (use **Show Secret** to unmask) to authenticate with your own Google OAuth2 client instead of rclone's shared built-in credentials (preventing Google sign-in rate limits). The Client Secret is encrypted on disk using Windows DPAPI (`dpapi:` prefix in `settings_multi.json`). Leave both blank to use rclone's default credentials. After saving changes, click **Sign In / Re-Authenticate** on the main window.
  * **Requesting Credentials (NOAA/NMFS):** Submit a request for a Desktop OAuth2 Client ID & Secret through the [NMFS OCIO Fisheries Digital Service Portal](https://apps-st.fisheries.noaa.gov/jira/servicedesk/customer/portal/14/create/394). You can also open this portal directly from the in-app **User Guide → 4. Custom OAuth (NMFS Portal)** tab.

![Global Settings - Custom OAuth, Paths, and Cache](docs/images/settings-top.png)

### Executable Paths
| Setting | Default | What It Does & When to Change |
| :--- | :--- | :--- |
| **Rclone Folder Path** | *(empty — uses `PATH`)* | Folder containing `rclone.exe` (e.g., `C:\Tools\rclone`). Leave blank if `rclone.exe` is already in your Windows `PATH`. |
| **WinFSP Bin Path** | *(empty — uses `PATH`)* | Folder containing WinFsp binaries (typically `C:\Program Files (x86)\WinFsp\bin`). Leave blank if WinFsp is already on `PATH`. |

### Global Cache Settings
Because Rclone runs with `--vfs-cache-mode full`, files are staged on local disk for reliable random-access reads and background uploads.

| Setting | Default | What It Does & When to Change |
| :--- | :--- | :--- |
| **Cache Directory** | `C:\RcloneCache` | Local folder where Rclone stores cached file chunks and pending uploads. Point this to a fast **SSD** with plenty of free space. Avoid slow HDDs or near-full system drives. |
| **Max Cache Storage Size (GB)** | `20` GB | Maximum disk space Rclone may use inside Cache Directory (`1–1048576` GB). When full, Rclone evicts the oldest unused cached files. Increase if you routinely work with large datasets; decrease on small disks. |
| **Cache TTL (Hours)** | `1` Hour | How long (`1–8760` hours) an inactive file remains in the local cache before becoming eligible for cleanup. Higher values speed up reopening files; lower values free local disk space sooner. |

### Transfer & Network Performance
| Setting | Default | Range | What It Does & When to Change |
| :--- | :--- | :--- | :--- |
| **Parallel Files (`--transfers`)** | `8` | `1–128` | Number of **separate files** uploaded or downloaded concurrently. Increase (e.g., `12–16`) when syncing many medium files; lower (`4`) on slow connections or low-RAM machines. |
| **Metadata Checkers** | `16` | `1–256` | Number of parallel directory/metadata checks. Higher values speed up scanning large folders with thousands of objects. |
| **Buffer per Open File (MB)** | `64` MB | `1–4096` MB | In-memory RAM buffer allocated per open file. Higher values smooth out sequential streaming; note that total RAM scales with `Parallel Files × Buffer`. |
| **Read Ahead (MB)** | `256` MB | `0–65536` MB | Extra sequential data Rclone pre-fetches ahead of the current read position. Helps large sequential reads (video, archives, large backups). |
| **Streams per Large File (`1–12`)** | `8` | `1–12` | Number of parallel HTTP streams Rclone uses to split a **single large file ($\ge 64\text{ MB}$)** and VFS chunked reads. Higher values (`8–12`) maximize throughput on fast networks; lower values (`2–4`) reduce socket/CPU load. |
| **Read Chunk Size (MB)** | `64` MB | `1–4096` MB | Chunk size for VFS reads and multi-stream transfers. Larger chunks (`64–128` MB) reduce HTTP request overhead on fast links; smaller chunks (`16–32` MB) lower memory per stream. |
| **Force HTTP/1.1 (Disable HTTP/2) for all drives** | Unchecked (`False`) | On / Off | Forces Rclone to use HTTP/1.1 (`--disable-http2`) across all mounts. **Leave unchecked** on normal networks (HTTP/2 multiplexing is much faster for small files); enable **only** behind strict corporate proxies/VPNs that drop HTTP/2. |
| **Mount as Network Drive (`--network-mode`)** | Unchecked (`False`) | On / Off | Registers mounts as Windows Network Drives via WinFsp, avoiding Windows Search indexing and local-disk scanning delays. On Save, the app automatically verifies Windows' `WinFsp.Np` NetworkProvider registry entry and offers 1-click UAC repair if corrupted. |

![Global Settings - Read Optimization](docs/images/settings-bottom.png)

### Read Optimization
| Setting | Default | Range | What It Does & When to Change |
| :--- | :--- | :--- | :--- |
| **Directory Cache Time (Minutes)** | `5` min | `0–10080` | How long folder listings are cached locally before Rclone re-queries GCS (`0` uses a 15-second window). Higher values make Explorer folder browsing much faster, but files uploaded externally (e.g., via Cloud Console) take longer to appear. |
| **Attribute Timeout (Seconds)** | `10` sec | `0–3600` | How long Windows caches file attributes (size, timestamps) before re-checking Rclone. Higher values reduce metadata round-trips when opening folders with many files. |
| **Fast Fingerprint** | Checked (`True`) | On / Off | Uses file size + modification time instead of computing full MD5 hashes to verify cached files. Keep **checked** for fast re-opening of cached files. |
| **Skip Checksum (No Checksum)** | Unchecked (`False`) | On / Off | Passes `--no-checksum`, skipping MD5 verification on reads and uploads. Slightly faster transfers, but disables hash-level integrity verification. |
| **Skip Modification Times (No Modtime)** | Unchecked (`False`) | On / Off | Passes `--no-modtime`, skipping modification-time metadata reads/writes. Speeds up listings and uploads at the cost of approximate timestamps. |

> **Applying Changes:** If any drives are currently mounted when you click **Save Settings**, the app will ask whether to remount them immediately so your new settings take effect right away.

---

## 6. Logs & Troubleshooting

All application configuration and log files are stored under:

```text
%APPDATA%\GCSMountApp
```

* `settings_multi.json` — saved Global Settings and drive profiles.
* `rclone.log` — application launch, mount command, and Cloud Console cleanup log.
* `rclone_<drive>.log` — per-drive Rclone log (for example, `rclone_Z.log`).

**Common Troubleshooting Steps:**
* **Drive fails to mount immediately:** Check the **Mount Failed** popup or inspect `%APPDATA%\GCSMountApp\rclone_<drive>.log` to verify WinFsp is installed and your `Cache Directory` is writable.
* **Explorer shows a red X (`Disconnected Network Drive`):** Open **Settings** and click **Save Settings**—if `WinFsp.Np` is corrupted in Windows Registry, the app detects it and offers a 1-click UAC repair (restart Explorer afterward), or uncheck **Mount as Network Drive (`--network-mode`)**.
* **Browser does not open during Sign In / Google rate limit:** Click **Sign In to Google Cloud** again (the app terminates stuck `rclone.exe` auth processes on port `53682`), or request a dedicated Client ID & Secret via the [NMFS OCIO Fisheries Digital Service Portal](https://apps-st.fisheries.noaa.gov/jira/servicedesk/customer/portal/14/create/394) and enter them at the top of **Settings**.
* **Verify Cache vs. Network Reads:** Tail `%APPDATA%\GCSMountApp\rclone_<drive>.log` (watch `total size X GiB`), check `(Invoke-RestMethod http://127.0.0.1:5595/core/stats -Method Post).bytes` before and after loading a dataset, or inspect `rclone.exe` in Windows Resource Monitor (`resmon.exe`).

![In-App Interactive User Guide](docs/images/user-guide.png)
