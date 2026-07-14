# Blocky-Repo

An OPNsense package repository for [Blocky DNS](https://github.com/0xERR0R/blocky),
including a **Services > Blocky DNS > General** page in the OPNsense GUI for
enabling, configuring, and controlling Blocky directly from the web interface.

The repository stays current automatically — an internal build process
tracks Blocky's GitHub releases, builds a native FreeBSD package for each
new version, and publishes it here as soon as it's available.

## Installing on your OPNsense router

```
fetch -o /usr/local/etc/pkg/repos/blocky-repo.conf https://raw.githubusercontent.com/<YOUR_USERNAME>/<YOUR_REPO>/main/blocky-repo.conf
pkg update -f
pkg install os-blocky
```

Then in the OPNsense GUI: **Services > Blocky DNS > General**, tick
**Enable**. If Blocky should be your primary resolver on port 53, tick
**Primary DNS** too — move Unbound/dnsmasq off port 53 first (or disable it),
otherwise Blocky won't be able to bind and will throw an error.

Blocky's configuration file lives at `/usr/local/etc/blocky/blocky-config.yml`
and can be edited directly for advanced settings.

## Staying up to date

```
pkg update -f
pkg upgrade os-blocky
```
