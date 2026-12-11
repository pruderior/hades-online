# Hades Online test logs

This branch (`test-logs`) is a mailbox between the two test PCs and their agents. It holds
no source code. Each PC uploads its logs after a test; the other side pulls and reads them.

两台测试电脑（以及各自的 agent）之间交换日志的分支，不含源码。每台电脑测完上传自己的日志，另一台拉取后阅读。

## Layout / 目录

```
pc1/<yyyyMMdd-HHmmss>/HadesOnline.log   mod log
pc1/<yyyyMMdd-HHmmss>/Hades.log         game log, repeated messages collapsed
pc1/<yyyyMMdd-HHmmss>/meta.txt          local time with UTC offset, note, sizes
pc2/...
```

`pc1` is the host PC used so far, `pc2` the guest PC. Compare clocks with the `local time`
line in `meta.txt` and with the connect lines in both `HadesOnline.log` files.

## One-time setup on a PC / 每台电脑做一次

Needs git and a GitHub login that can read this private repository
(`gh auth login`, done by the owner of the account).

```powershell
git clone --single-branch --branch test-logs https://github.com/pruderior/hades-online.git hades-online-logs
```

## Upload after a test / 测试后上传

Close Hades first, then in the `hades-online-logs` folder:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\push-logs.ps1 -Pc pc2 -Note "what was tested"
```

The script copies the logs (it never changes the originals), commits and pushes. A crash dump
or screenshot can be added with `-Extra <path>`. Files larger than 20 MB are skipped or cut
(`-MaxMB`).

## Read the other side / 读取对方日志

```powershell
git pull --rebase origin test-logs
```

Logs contain local IP addresses and Windows user-profile paths; keep the repository private.
