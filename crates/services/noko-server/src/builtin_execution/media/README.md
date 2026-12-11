# Media tool configuration

Media operations require an operator-owned container profile in the container
registry. Select its concrete profile name in `~/.noko/config.toml`:

```toml
[media.tools]
container = "media-ffmpeg"
memoryMib = 1024
cpus = 2
pids = 64
timeoutSeconds = 600
```

The four resource settings are optional. Their permitted ranges are 64–8192 MiB,
1–8 CPUs, 16–256 processes, and 1–3600 seconds respectively. The profile must
resolve to a locally available, image-ID-pinned container. Default-container
environment overrides do not select the media image. Host executable paths are
not accepted, and workflow or project configuration cannot grant media tools.
An invalid or unavailable profile disables media tools. On macOS, media tools
require a Linux container engine until Apple Container admission.
