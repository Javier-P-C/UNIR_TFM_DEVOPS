"""
Checks for gymscreen/config.py: which source each ENV reads from, and how the
AWS branch reports missing values and failing services.

Hermetic: the Azure and AWS SDKs are replaced by fakes in sys.modules, and each
check loads a fresh copy of config.py with its own environment, so nothing
reaches the network and the real gymscreen.config is not touched. In the Azure
checks boto3 cannot be imported, and in the AWS checks the Azure SDK cannot:
each branch is shown not to need the other cloud.

Not part of CI. Run from backend/gymscreen:
    python -m unittest -v gymscreen.test_config
"""

import importlib.util
import os
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

from django.core.exceptions import ImproperlyConfigured

CONFIG_PATH = Path(__file__).resolve().parent / "config.py"

SECRET_VALUES = {"DJANGO_SECRET_KEY": "secret-key", "DB_PASSWORD": "db-password"}
SETTING_VALUES = {
    "ALLOWED_HOSTS": "app.example",
    "DB_NAME": "tfm",
    "DB_HOST": "db.example",
    "DB_PORT": "5432",
    "DB_USER": "tfm_app",
    "CORS_ALLOWED_ORIGINS": "https://app.example",
}
EXPECTED = {**SECRET_VALUES, **SETTING_VALUES}

AZURE_ENV = {"KEY_VAULT_URL": "https://kv.example", "APP_CONFIG_ENDPOINT": "https://appcs.example"}
AWS_ENV = {
    "AWS_REGION": "us-east-1",
    "AWS_SECRETS_PREFIX": "tfm-unir/recuperacion",
    "AWS_PARAMETERS_PREFIX": "/tfm-unir/recuperacion",
}
AZURE_MODULES = [
    "azure",
    "azure.appconfiguration",
    "azure.core",
    "azure.core.exceptions",
    "azure.identity",
    "azure.keyvault",
    "azure.keyvault.secrets",
]
AWS_MODULES = ["boto3", "botocore", "botocore.exceptions"]


# ---------- Azure fakes ----------
class AzureError(Exception):
    pass


class ResourceNotFoundError(AzureError):
    pass


def azure_modules(calls, secrets=None, settings=None):
    """Fake Azure SDK. secrets: Key Vault names (hyphens) -> value; settings: label -> {key: value}."""
    secrets = {k.replace("_", "-"): v for k, v in SECRET_VALUES.items()} if secrets is None else secrets
    settings = settings if settings is not None else {"dev": SETTING_VALUES, "prod": SETTING_VALUES}

    class SecretClient:
        def __init__(self, vault_url, credential):
            calls.append(("key_vault", vault_url))

        def get_secret(self, name):
            if name not in secrets:
                raise ResourceNotFoundError(name)
            return types.SimpleNamespace(value=secrets[name])

    class AzureAppConfigurationClient:
        def __init__(self, base_url, credential):
            calls.append(("app_configuration", base_url))

        def list_configuration_settings(self, label_filter):
            calls.append(("label", label_filter))
            items = settings.get(label_filter, {})
            return [types.SimpleNamespace(key=k, value=v) for k, v in items.items()]

    exceptions = types.ModuleType("azure.core.exceptions")
    exceptions.AzureError = AzureError
    exceptions.ResourceNotFoundError = ResourceNotFoundError
    modules = {name: types.ModuleType(name) for name in AZURE_MODULES}
    modules["azure.core.exceptions"] = exceptions
    modules["azure.identity"].DefaultAzureCredential = lambda: object()
    modules["azure.keyvault.secrets"].SecretClient = SecretClient
    modules["azure.appconfiguration"].AzureAppConfigurationClient = AzureAppConfigurationClient
    return modules


# ---------- AWS fakes ----------
class BotoCoreError(Exception):
    pass


class ClientError(Exception):
    def __init__(self, code):
        super().__init__(f"An error occurred ({code})")
        self.response = {"Error": {"Code": code}}


def aws_modules(calls, secrets=None, pages=None, secret_error=None, ssm_error=None):
    """Fake boto3. secrets: secret id -> value; pages: Parameter Store pages of (name, value)."""
    secrets = (
        {f"tfm-unir/recuperacion/{k}": v for k, v in SECRET_VALUES.items()} if secrets is None else secrets
    )
    if pages is None:
        parameters = [(f"/tfm-unir/recuperacion/{k}", v) for k, v in SETTING_VALUES.items()]
        # Two pages and a parameter that is not a setting: both have to be handled
        pages = [parameters[:3], parameters[3:] + [("/tfm-unir/recuperacion/OTHER", "ignored")]]

    class SecretsManager:
        def get_secret_value(self, SecretId):
            calls.append(("secret", SecretId))
            if secret_error:
                raise secret_error
            if SecretId not in secrets:
                raise ClientError("ResourceNotFoundException")
            return {"SecretString": secrets[SecretId]}

    class Paginator:
        def paginate(self, Path, Recursive):
            calls.append(("parameters", Path, Recursive))
            if ssm_error:
                raise ssm_error
            return [{"Parameters": [{"Name": n, "Value": v} for n, v in page]} for page in pages]

    class Ssm:
        def get_paginator(self, operation):
            calls.append(("paginator", operation))
            return Paginator()

    def client(service, region_name):
        calls.append(("client", service, region_name))
        return {"secretsmanager": SecretsManager, "ssm": Ssm}[service]()

    exceptions = types.ModuleType("botocore.exceptions")
    exceptions.BotoCoreError = BotoCoreError
    exceptions.ClientError = ClientError
    boto3 = types.ModuleType("boto3")
    boto3.client = client
    return {"boto3": boto3, "botocore": types.ModuleType("botocore"), "botocore.exceptions": exceptions}


def blocked(names):
    """sys.modules entries set to None: importing them raises ImportError."""
    return {name: None for name in names}


def load(env, modules):
    """Fresh copy of config.py, loaded with exactly this environment and these modules."""
    with mock.patch.dict(os.environ, env, clear=True), mock.patch.dict(sys.modules, modules):
        spec = importlib.util.spec_from_file_location("config_under_check", CONFIG_PATH)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module


class AzureBranch(unittest.TestCase):
    def check_env(self, env_name):
        calls = []
        modules = {**azure_modules(calls), **blocked(AWS_MODULES)}
        config = load({"ENV": env_name, **AZURE_ENV}, modules)
        self.assertEqual(dict(config.CONFIG), EXPECTED)
        self.assertIn(("label", env_name), calls)
        self.assertIn(("key_vault", AZURE_ENV["KEY_VAULT_URL"]), calls)

    def test_dev_reads_azure_with_its_label(self):
        self.check_env("dev")

    def test_prod_reads_azure_with_its_label(self):
        self.check_env("prod")

    def test_missing_azure_variable_fails(self):
        modules = {**azure_modules([]), **blocked(AWS_MODULES)}
        with self.assertRaisesRegex(ImproperlyConfigured, "requires the KEY_VAULT_URL environment variable"):
            load({"ENV": "dev", "APP_CONFIG_ENDPOINT": AZURE_ENV["APP_CONFIG_ENDPOINT"]}, modules)


class AwsBranch(unittest.TestCase):
    def test_recuperacion_reads_aws(self):
        calls = []
        modules = {**aws_modules(calls), **blocked(AZURE_MODULES)}
        config = load({"ENV": "recuperacion", **AWS_ENV}, modules)
        self.assertEqual(dict(config.CONFIG), EXPECTED)
        self.assertIn(("client", "secretsmanager", "us-east-1"), calls)
        self.assertIn(("client", "ssm", "us-east-1"), calls)
        self.assertIn(("secret", "tfm-unir/recuperacion/DJANGO_SECRET_KEY"), calls)
        self.assertIn(("parameters", "/tfm-unir/recuperacion", False), calls)

    def test_trailing_slash_in_prefixes(self):
        calls = []
        modules = {**aws_modules(calls), **blocked(AZURE_MODULES)}
        env = {
            **AWS_ENV,
            "ENV": "recuperacion",
            "AWS_SECRETS_PREFIX": "tfm-unir/recuperacion/",
            "AWS_PARAMETERS_PREFIX": "/tfm-unir/recuperacion/",
        }
        config = load(env, modules)
        self.assertEqual(dict(config.CONFIG), EXPECTED)
        self.assertIn(("secret", "tfm-unir/recuperacion/DB_PASSWORD"), calls)
        self.assertIn(("parameters", "/tfm-unir/recuperacion", False), calls)

    def test_each_aws_variable_is_required(self):
        for name in AWS_ENV:
            with self.subTest(variable=name):
                env = {"ENV": "recuperacion", **{k: v for k, v in AWS_ENV.items() if k != name}}
                modules = {**aws_modules([]), **blocked(AZURE_MODULES)}
                with self.assertRaisesRegex(ImproperlyConfigured, f"requires the {name} environment variable"):
                    load(env, modules)

    def test_missing_secret_is_reported_as_missing(self):
        secrets = {"tfm-unir/recuperacion/DJANGO_SECRET_KEY": "secret-key"}
        modules = {**aws_modules([], secrets=secrets), **blocked(AZURE_MODULES)}
        with self.assertRaisesRegex(ImproperlyConfigured, r"Missing configuration for ENV=recuperacion: DB_PASSWORD$"):
            load({"ENV": "recuperacion", **AWS_ENV}, modules)

    def test_missing_parameter_is_reported_as_missing(self):
        # DB_HOST is written by the environment layer: before that, the setting is missing
        parameters = [(f"/tfm-unir/recuperacion/{k}", v) for k, v in SETTING_VALUES.items() if k != "DB_HOST"]
        modules = {**aws_modules([], pages=[parameters]), **blocked(AZURE_MODULES)}
        with self.assertRaisesRegex(ImproperlyConfigured, r"Missing configuration for ENV=recuperacion: DB_HOST$"):
            load({"ENV": "recuperacion", **AWS_ENV}, modules)

    def test_other_secrets_manager_error_fails(self):
        modules = {**aws_modules([], secret_error=ClientError("AccessDeniedException")), **blocked(AZURE_MODULES)}
        with self.assertRaisesRegex(ImproperlyConfigured, "Secrets Manager tfm-unir/recuperacion/DJANGO_SECRET_KEY failed"):
            load({"ENV": "recuperacion", **AWS_ENV}, modules)

    def test_secrets_manager_connection_error_fails(self):
        modules = {**aws_modules([], secret_error=BotoCoreError("no connection")), **blocked(AZURE_MODULES)}
        with self.assertRaisesRegex(ImproperlyConfigured, "Secrets Manager tfm-unir/recuperacion/DJANGO_SECRET_KEY failed"):
            load({"ENV": "recuperacion", **AWS_ENV}, modules)

    def test_parameter_store_error_fails(self):
        modules = {**aws_modules([], ssm_error=ClientError("AccessDeniedException")), **blocked(AZURE_MODULES)}
        with self.assertRaisesRegex(ImproperlyConfigured, "Parameter Store /tfm-unir/recuperacion failed"):
            load({"ENV": "recuperacion", **AWS_ENV}, modules)

    def test_override_applies_to_settings_not_secrets(self):
        modules = {**aws_modules([]), **blocked(AZURE_MODULES)}
        env = {"ENV": "recuperacion", **AWS_ENV, "DB_HOST": "override.example", "DB_PASSWORD": "override"}
        config = load(env, modules)
        self.assertEqual(config.CONFIG["DB_HOST"], "override.example")
        self.assertEqual(config.CONFIG["DB_PASSWORD"], "db-password")


class Selection(unittest.TestCase):
    def test_unknown_env_fails(self):
        modules = {**blocked(AZURE_MODULES), **blocked(AWS_MODULES)}
        with self.assertRaisesRegex(ImproperlyConfigured, r"ENV must be one of \('local', 'dev', 'prod', 'recuperacion'\)"):
            load({"ENV": "staging"}, modules)

    def test_aws_variables_do_not_send_dev_to_aws(self):
        # With the AWS variables also present, dev still reads Azure and never imports boto3
        calls = []
        modules = {**azure_modules(calls), **blocked(AWS_MODULES)}
        config = load({"ENV": "dev", **AZURE_ENV, **AWS_ENV}, modules)
        self.assertEqual(dict(config.CONFIG), EXPECTED)
        self.assertIn(("label", "dev"), calls)

    def test_azure_variables_do_not_send_recuperacion_to_azure(self):
        calls = []
        modules = {**aws_modules(calls), **blocked(AZURE_MODULES)}
        config = load({"ENV": "recuperacion", **AWS_ENV, **AZURE_ENV}, modules)
        self.assertEqual(dict(config.CONFIG), EXPECTED)


if __name__ == "__main__":
    unittest.main()
