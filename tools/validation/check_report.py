import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator

schema_path = Path(__file__).resolve().parents[2] / 'backend' / 'contracts' / 'roo-industries-backend-contracts.schema.json'
schema = json.loads(schema_path.read_text(encoding='utf-8'))
definition, report = sys.argv[1], sys.argv[2]
validator = Draft202012Validator({'$defs': schema['$defs'], '$ref': '#/$defs/' + definition})
document = json.loads(Path(report).read_text(encoding='utf-8-sig'))
for key in sys.argv[3:]:
    document = document[key]
errors = list(validator.iter_errors(document))
for error in errors:
    print(definition + ' ' + '/'.join(str(part) for part in error.absolute_path) + ': ' + error.message)
sys.exit(1 if errors else 0)
