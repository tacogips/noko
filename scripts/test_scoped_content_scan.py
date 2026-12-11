import unittest

from scoped_content_scan import credential_found, prose_found


class ScopedContentScanTests(unittest.TestCase):
    def test_structured_keys_values_and_prefix_mentions(self):
        token = 'sk-or-' + 'a' * 20
        self.assertTrue(credential_found('{"nested": ["' + token + '"]}', '.json'))
        self.assertTrue(credential_found('api_key = "' + token + '"', '.toml'))
        self.assertTrue(credential_found('x = 1\n# ' + token, '.toml'))
        self.assertTrue(credential_found('{"' + token + '": "not a credential"}', '.json'))
        self.assertTrue(credential_found('{"' + token + '": 1}\n', '.jsonl'))
        for suffix in ('.json', '.jsonl'):
            self.assertTrue(credential_found('{ malformed\n' + token, suffix))
            self.assertFalse(credential_found('{ malformed\nsk-or-short', suffix))
        self.assertTrue(credential_found('sk-or-' + 'a' * 16, '.log'))
        self.assertFalse(credential_found('sk-or-' + 'a' * 15, '.log'))
        for name in ('name', 'id', 'example'):
            self.assertTrue(credential_found('{"' + name + '": "' + token + '"}', '.json'))
        self.assertFalse(credential_found('Documentation: the sk-or- prefix denotes a key', '.txt'))
        for command in ('rg', 'grep', 'git grep'):
            self.assertTrue(credential_found('$ ' + command + ' "' + token + '" logs', '.log'))
            self.assertFalse(credential_found('$ ' + command + ' "sk-or-short" logs', '.log'))
        self.assertTrue(credential_found('authorization: Bearer ' + token, '.log'))
        for line in ('OPENROUTER_API_KEY=' + token,
                     'export OPENROUTER_API_KEY="' + token + '"',
                     'OPENROUTER_API_KEY: ' + token,
                     'unlabeled ' + token, '# ' + token, '// ' + token):
            self.assertTrue(credential_found(line, '.log'))

    def test_only_rust_prose_matches_gateway_word(self):
        self.assertFalse(prose_found('enum Error { BadGateway }\nlet x = Error::BadGateway;'))
        self.assertTrue(prose_found('// The gateway is unavailable.'))
        self.assertTrue(prose_found('let message = "The gateway is unavailable";'))
        self.assertTrue(prose_found('let message = r#"Gateways are unavailable"#;'))
        self.assertFalse(prose_found('let identifier = "BadGateway";'))


if __name__ == '__main__':
    unittest.main()
