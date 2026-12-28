"""
Application configuration, loaded once at startup.

ENV=local         -> values from backend/env.local
ENV=dev|prod      -> secrets from Azure Key Vault (KEY_VAULT_URL),
                     non-sensitive settings from Azure App Configuration
                     (APP_CONFIG_ENDPOINT, label = ENV)
ENV=recuperacion  -> secrets from AWS Secrets Manager (AWS_SECRETS_PREFIX/<name>),
                     non-sensitive settings from AWS Systems Manager Parameter
                     Store (parameters under AWS_PARAMETERS_PREFIX), in AWS_REGION.
                     Credentials come from the default boto3 chain (EKS Pod
                     Identity in the cluster).

ENV alone decides the source: dev and prod always read from Azure and
recuperacion always from AWS, so an environment cannot read another cloud.

In every ENV, an environment variable named like a non-sensitive setting
(e.g. ALLOWED_HOSTS, DB_HOST) overrides the loaded value. Secrets cannot
be overridden.

Any missing value or failing service raises at import time, so the
container fails on startup instead of at request time.

Usage: from gymscreen.config import CONFIG; CONFIG["DB_HOST"]
"""

import os
from pathlib import Path
from types import MappingProxyType

from django.core.exceptions import ImproperlyConfigured

ENV = os.getenv("ENV", "local")
VALID_ENVS = ("local", "dev", "prod", "recuperacion")

# Credentials -> Key Vault or Secrets Manager
SECRETS = [
    "DJANGO_SECRET_KEY",
    "DB_PASSWORD",
]

# Non-sensitive settings -> App Configuration or Parameter Store
SETTINGS = [
    "ALLOWED_HOSTS",
    "DB_NAME",
    "DB_HOST",
    "DB_PORT",
    "DB_USER",
    "CORS_ALLOWED_ORIGINS",
]

ENV_FILE = Path(__file__).resolve().parent.parent.parent / "env.local"


def _load_local():
    from dotenv import dotenv_values

    if not ENV_FILE.exists():
        raise ImproperlyConfigured(f"ENV=local but {ENV_FILE} does not exist")
    return dotenv_values(ENV_FILE)


def _require_env(name):
    value = os.getenv(name)
    if not value:
        raise ImproperlyConfigured(f"ENV={ENV} requires the {name} environment variable")
    return value


def _load_azure():
    from azure.appconfiguration import AzureAppConfigurationClient
    from azure.core.exceptions import AzureError, ResourceNotFoundError
    from azure.identity import DefaultAzureCredential
    from azure.keyvault.secrets import SecretClient

    key_vault_url = _require_env("KEY_VAULT_URL")
    app_config_endpoint = _require_env("APP_CONFIG_ENDPOINT")
    credential = DefaultAzureCredential()
    values = {}

    # Key Vault: secret names only allow letters, digits and hyphens,
    # so DJANGO_SECRET_KEY is stored as DJANGO-SECRET-KEY
    secret_client = SecretClient(vault_url=key_vault_url, credential=credential)
    for name in SECRETS:
        try:
            values[name] = secret_client.get_secret(name.replace("_", "-")).value
        except ResourceNotFoundError:
            pass  # reported as missing below
        except AzureError as e:
            raise ImproperlyConfigured(f"Key Vault {key_vault_url} failed: {e}") from e

    app_config_client = AzureAppConfigurationClient(
        base_url=app_config_endpoint, credential=credential
    )
    try:
        for item in app_config_client.list_configuration_settings(label_filter=ENV):
            if item.key in SETTINGS:
                values[item.key] = item.value
    except AzureError as e:
        raise ImproperlyConfigured(
            f"App Configuration {app_config_endpoint} failed: {e}"
        ) from e

    return values


def _load_aws():
    import boto3
    from botocore.exceptions import BotoCoreError, ClientError

    region = _require_env("AWS_REGION")
    secrets_prefix = _require_env("AWS_SECRETS_PREFIX").rstrip("/")
    parameters_prefix = _require_env("AWS_PARAMETERS_PREFIX").rstrip("/")
    values = {}

    # Secrets Manager: one secret per name, e.g. tfm-unir/recuperacion/DB_PASSWORD
    secrets_client = boto3.client("secretsmanager", region_name=region)
    for name in SECRETS:
        secret_id = f"{secrets_prefix}/{name}"
        try:
            values[name] = secrets_client.get_secret_value(SecretId=secret_id)["SecretString"]
        except ClientError as e:
            if e.response.get("Error", {}).get("Code") == "ResourceNotFoundException":
                continue  # reported as missing below
            raise ImproperlyConfigured(f"Secrets Manager {secret_id} failed: {e}") from e
        except BotoCoreError as e:
            raise ImproperlyConfigured(f"Secrets Manager {secret_id} failed: {e}") from e

    # Parameter Store: one parameter per setting, e.g. /tfm-unir/recuperacion/DB_HOST
    ssm_client = boto3.client("ssm", region_name=region)
    try:
        pages = ssm_client.get_paginator("get_parameters_by_path").paginate(
            Path=parameters_prefix, Recursive=False
        )
        for page in pages:
            for parameter in page["Parameters"]:
                name = parameter["Name"].rsplit("/", 1)[-1]
                if name in SETTINGS:
                    values[name] = parameter["Value"]
    except (BotoCoreError, ClientError) as e:
        raise ImproperlyConfigured(
            f"Parameter Store {parameters_prefix} failed: {e}"
        ) from e

    return values


def _apply_overrides(values):
    """
    An environment variable with the same name overrides a non-sensitive
    setting (e.g. ALLOWED_HOSTS or DB_HOST set in the Kubernetes manifest).
    Secrets are never overridden: they only come from env.local, Key Vault or
    Secrets Manager.
    """
    for name in SETTINGS:
        override = os.getenv(name)
        if override:
            values[name] = override
    return values


def _load():
    if ENV not in VALID_ENVS:
        raise ImproperlyConfigured(f"ENV must be one of {VALID_ENVS}, got {ENV!r}")

    if ENV == "local":
        values = _load_local()
    elif ENV == "recuperacion":
        values = _load_aws()
    else:  # dev, prod
        values = _load_azure()

    values = _apply_overrides(values)  # for test purposes, e.g. DB_HOST=localhost

    missing = [name for name in SECRETS + SETTINGS if not values.get(name)]
    if missing:
        raise ImproperlyConfigured(
            f"Missing configuration for ENV={ENV}: {', '.join(missing)}"
        )
    return {name: values[name] for name in SECRETS + SETTINGS}


CONFIG = MappingProxyType(_load())
