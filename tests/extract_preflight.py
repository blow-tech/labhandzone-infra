"""Extract only the read-only storage preflight for isolated mocks; never run a playbook."""
from pathlib import Path
import yaml
root=Path(__file__).resolve().parents[1]
tasks=yaml.safe_load((root/'ansible/roles/iscsi_target/tasks/main.yml').read_text())
script=tasks[0]['ansible.windows.win_powershell']['script']
(root/'tests/storage-preflight.fixture.ps1').write_text(script)

sql_tasks = yaml.safe_load((root/'ansible/roles/sql_server_fci/tasks/main.yml').read_text())
setup = next(t for t in sql_tasks if t.get('register') == 'sql_server_fci_sql_setup_result')
assert setup['no_log'] and not setup['diff']
assert setup['ansible.windows.win_powershell']['sensitive_parameters'][0]['name'] == 'Configuration'
(root/'tests/sql-setup.fixture.ps1').write_text(setup['ansible.windows.win_powershell']['script'])
