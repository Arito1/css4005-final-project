"""My variant must be applied everywhere, and generated passwords must satisfy its policy."""

import re
import secrets
import string
from pathlib import Path

import pytest

from app.security import check_password

ROOT = Path(__file__).parent.parent


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


VARIANT = {
    name: value.strip().strip('"')
    for name, value in re.findall(r"^(\w+)\s*=\s*([^#\n]+)", read("terraform/platform/terraform.tfvars"), re.M)
}


def generate_password(length: int = 40) -> str:
    """Same rules as random_password in terraform/modules/security: letters and digits, at least 2 of each kind."""
    kinds = [string.ascii_lowercase, string.ascii_uppercase, string.digits]
    chars = [secrets.choice(kind) for kind in kinds for _ in range(2)]
    chars += [secrets.choice("".join(kinds)) for _ in range(length - len(chars))]
    secrets.SystemRandom().shuffle(chars)
    return "".join(chars)


def test_generated_passwords_pass_the_policy():
    for _ in range(200):
        assert check_password(
            generate_password(),
            min_length=int(VARIANT["password_min_length"]),
            require_symbol=VARIANT["password_require_symbol"] == "true",
        )["ok"]


@pytest.mark.parametrize("weak", ["Short1", "Elevenchar1", "nouppercase123", "NOLOWERCASE123", "NoDigitsAtAllHere"])
def test_weak_passwords_are_rejected(weak):
    assert not check_password(weak, min_length=int(VARIANT["password_min_length"]))["ok"]


def test_symbol_is_optional_in_my_variant():
    assert check_password("TwelveChars12")["ok"]
    assert not check_password("TwelveChars12", require_symbol=True)["ok"]


def test_kubernetes_and_budget_match_the_variant():
    app = read("k8s/app/app.yaml")
    assert f'APP_NAME: "{VARIANT["theme"]}"' in app
    assert f"averageUtilization: {VARIANT['hpa_cpu_target']} " in app
    assert f'PASSWORD_MIN_LENGTH: "{VARIANT["password_min_length"]}"' in app
    assert f'PASSWORD_REQUIRE_SYMBOL: "{VARIANT["password_require_symbol"]}"' in app
    bootstrap = read("terraform/bootstrap/main.tf")
    assert f"default = {VARIANT['monthly_budget_usd']}\n" in bootstrap
    assert f'default = "{VARIANT["resource_prefix"]}"' in bootstrap


def test_backup_schedule_meets_rpo():
    minutes = int(re.search(r"every pg-backup '\*:0/(\d+)'", read("startup/postgres.sh")).group(1))
    assert minutes < int(VARIANT["rpo_minutes"])
