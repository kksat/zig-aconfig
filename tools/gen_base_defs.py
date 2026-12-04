#!/usr/bin/env python3
"""Generate src/base_defs.json from the pinned ansible-core's base.yml.

The base configuration definitions (setting name -> definition with
default/env/ini/type/...) only exist as a YAML file inside the ansible-core
package, and they drift between releases. Like zig-adoc's keywords/jinja
data, we vendor them per parity line: this script reads base.yml from a
pinned ansible-core installation and emits a JSON document that the Zig
side loads at runtime (JSON is a YAML subset, so the existing yaml parser
reads it).

Usage: gen_base_defs.py <ansible-home> <out.json>
  <ansible-home> is the path to the `ansible` python package directory
  (e.g. .compare-env/venv/lib/python3.13/site-packages/ansible).
"""

from __future__ import annotations

import json
import sys
import os

import yaml


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    ansible_home, out_path = sys.argv[1], sys.argv[2]

    base_yml = os.path.join(ansible_home, 'config', 'base.yml')
    with open(base_yml, 'rb') as f:
        defs = yaml.safe_load(f) or {}

    release = os.path.join(ansible_home, 'release.py')
    ns = {}
    with open(release, 'rb') as f:
        exec(compile(f.read(), release, 'exec'), ns)
    version = ns['__version__']

    doc = {
        'ansible_core_version': version,
        'base_defs': defs,
    }
    with open(out_path, 'w', encoding='utf-8') as f:
        json.dump(doc, f, sort_keys=False, indent=1, ensure_ascii=True)
        f.write('\n')
    print(f'wrote {out_path}: {len(defs)} settings from ansible-core {version}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
