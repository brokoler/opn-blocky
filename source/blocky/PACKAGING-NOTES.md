# Packaging notes

The official OPNsense plugin build (`opnsense/plugins` + `opnsense/tools`)
compiles packages inside a full FreeBSD ports/jail environment via
`Mk/plugins.mk`. That toolchain needs a multi-gigabyte ports tree checkout
and isn't something you'd want to run repeatedly on a home router.

`autobuilder.sh` instead builds the package directly with the `pkg(8)`
tool that already ships on every OPNsense install:

1. A JSON `+MANIFEST` is generated on the fly (name, version, origin,
   maintainer, description, categories, a `pre-deinstall` script to stop
   the service cleanly).
2. The Blocky binary + all files below are staged into a temporary
   filesystem tree under the package's `/usr/local/...` prefix.
3. `pkg create -m <manifest> -r <staged tree> -o <output>` builds the
   actual `.pkg` archive — this is the same tool and file format
   OPNsense's own repo uses, just without the ports jail.
4. `pkg repo <output dir>` regenerates the repository catalog
   (`meta`, `meta.conf`, `data.pkg`, `packagesite.pkg`) from whatever
   `.pkg` files are present — again, the real FreeBSD tool, not a
   hand-rolled format.

The GUI/service integration (Services > Blocky DNS > General) below is
functionally the same wiring used by the upstream
[gspannu/OPN-Plugins-Source](https://github.com/gspannu/OPN-Plugins-Source)
project (`dns/blocky`), reused here with thanks — OPNsense's menu/ACL/MVC
model, form, and service-action files:

- `src/opnsense/mvc/app/models/OPNsense/Blocky/Menu/Menu.xml` — adds
  **Services > Blocky DNS > General** to the sidebar
- `src/opnsense/mvc/app/models/OPNsense/Blocky/General.xml` +
  `forms/general.xml` — the Enable / Primary DNS checkboxes
- `src/opnsense/mvc/app/controllers/...` — the page + its `/api/blocky/...`
  endpoints (get/set config, start/stop/restart/status)
- `src/opnsense/service/...` — configd action definitions + the
  `/etc/rc.conf.d/blocky` template that the Enable checkbox toggles
- `src/etc/rc.d/blocky` — the actual FreeBSD service script
- `src/etc/inc/plugins.inc.d/blocky.inc` — registers Blocky with
  OPNsense's DNS-services list (needed so it can claim port 53 as the
  primary resolver)

None of this changes from run to run — only the Blocky binary itself
does. `autobuilder.sh` pulls these files fresh from this repo's `main`
branch on every run, so editing anything in `source/blocky/src/` and
pushing to GitHub is all it takes to change the GUI.

## A note on the copyright headers

Six files under `src/` still carry their original
`Copyright (C) 2024 Guru Pannu <opnsense@gurupannu.com> / All rights
reserved.` header:

- `src/etc/inc/plugins.inc.d/blocky.inc`
- `src/opnsense/mvc/app/controllers/OPNsense/Blocky/GeneralController.php`
- `src/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/GeneralController.php`
- `src/opnsense/mvc/app/controllers/OPNsense/Blocky/Api/ServiceController.php`
- `src/opnsense/mvc/app/models/OPNsense/Blocky/General.php`
- `src/opnsense/mvc/app/views/OPNsense/Blocky/general.volt`

`OPN-Plugins-Source` has no LICENSE file, so that header is the only
attribution this adapted code has — it's left in place deliberately,
not an oversight. If you want these fully your own, either get explicit
permission/a license from the original author, or have these six files
rewritten from scratch against OPNsense's own MVC plugin docs instead of
adapted from this implementation.
