#!/usr/bin/env python3
"""Run the workflow's actual usage-selection shell with simulated API responses."""

import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap

workflow = Path('.github/workflows/ci-runner-routing.yml').read_text()
step = workflow.split('      - name: Select a runner from current monthly usage\n', 1)[1]
shell = textwrap.dedent(step.split('        run: |\n', 1)[1])

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    subprocess.run(
        ['openssl', 'genpkey', '-algorithm', 'RSA', '-pkeyopt', 'rsa_keygen_bits:2048', '-out', str(root / 'key.pem')],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    credentials = {'app_id': '1', 'installation_id': '2', 'private_key': (root / 'key.pem').read_text()}
    encoded = base64.b64encode(json.dumps(credentials).encode()).decode()
    (root / 'secret.json').write_text(json.dumps({'payload': {'data': encoded}}))
    (root / 'token.json').write_text(json.dumps({'token': 'fake-test-token'}))
    curl = root / 'curl'
    curl.write_text('''#!/bin/sh
out=''; url=''
while [ "$#" -gt 0 ]; do
  case "$1" in --output) out=$2; shift 2;; http*) url=$1; shift;; *) shift;; esac
done
case "$url" in
  *secretmanager*) code=${MOCK_SECRET:-200}; data="$MOCK_ROOT/secret.json";;
  *access_tokens*) code=${MOCK_TOKEN:-201}; data="$MOCK_ROOT/token.json";;
  *billing/usage/summary*) code=${MOCK_USAGE:-200}; data="$MOCK_ROOT/usage.json";;
  *) exit 2;;
esac
[ -n "$out" ] && cp "$data" "$out"
printf '%s' "$code"
''')
    curl.chmod(0o755)

    def body(quantity):
        item = {'product': 'Actions', 'sku': 'actions_linux'}
        if quantity is not None:
            item['grossQuantity'] = quantity
        return json.dumps({'usageItems': [item]})

    cases = [
        ('missing authentication', {}, '', '{}', 'oci-ci', 'unknown'),
        ('secret request fails', {'MOCK_SECRET': '503'}, 'fake', '{}', 'oci-ci', 'unknown'),
        ('app token request fails', {'MOCK_TOKEN': '403'}, 'fake', '{}', 'oci-ci', 'unknown'),
        ('usage request fails', {'MOCK_USAGE': '503'}, 'fake', '{}', 'oci-ci', 'unknown'),
        ('missing usageItems', {}, 'fake', '{}', 'oci-ci', 'unknown'),
        ('invalid JSON', {}, 'fake', '{', 'oci-ci', 'unknown'),
        ('negative quantity', {}, 'fake', body(-1), 'oci-ci', 'unknown'),
        ('missing quantity', {}, 'fake', body(None), 'oci-ci', 'unknown'),
        ('below threshold', {}, 'fake', body(217), 'ubuntu-latest', '217'),
        ('at threshold', {}, 'fake', body(1850), 'oci-ci', '1850'),
        ('valid empty usage', {}, 'fake', '{"usageItems":[]}', 'ubuntu-latest', '0'),
    ]
    for name, overrides, token, response, runner, minutes in cases:
        (root / 'usage.json').write_text(response)
        output = root / 'output'
        output.write_text('')
        env = dict(os.environ, **overrides, PATH=f'{root}:{os.environ["PATH"]}', MOCK_ROOT=str(root),
                   GCP_ACCESS_TOKEN=token, GCP_AUTH_OUTCOME='mocked', HOSTED_MINUTES_LIMIT='1850',
                   RUNNER_TEMP=str(root), GITHUB_OUTPUT=str(output))
        result = subprocess.run(['bash', '-e', '-c', shell], env=env, text=True, capture_output=True)
        actual = output.read_text().splitlines()
        expected = [f'runner={runner}', f'usage_minutes={minutes}']
        if result.returncode or actual != expected:
            raise AssertionError(f'{name}: rc={result.returncode}, output={actual}, stderr={result.stderr}')
        print(f'{name}: passed')
