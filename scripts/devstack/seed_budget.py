#!/usr/bin/env python3
"""Idempotent synthetic UAT seed for local Hestia / Vesta mobile testing."""
from __future__ import annotations

import calendar
from datetime import date, datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from zoneinfo import ZoneInfo

from sqlalchemy import select

from hestia import auth, db, store_sql
from hestia.budget.account_metadata import apply_account_metadata, parse_account_metadata
from hestia.budget.analytics_core import financial_fingerprint
from hestia.budget.analytics_store import BudgetAnalyticsStore
from hestia.budget.analytics_views import BudgetAnalyticsViews
from hestia.budget.bank_metadata import MetadataCollector
from hestia.budget.config import BudgetConfig, ConnectionConfig
from hestia.budget.normalize import AccountSnapshot, Snapshot, normalize_balances, normalize_transaction
from hestia.budget.receipt_parser import LINE_FIELDS
from hestia.budget.receipt_store import BudgetReceiptStore
from hestia.budget.store import BudgetStore

WARSAW_TZ = ZoneInfo("Europe/Warsaw")
TEST_USER = "devowner"
CONNECTION_ID = "dev-synthetic-bank"
APPLICATION_ID = "11111111-2222-4333-8444-555555555555"
CHECKING_HASH = "dev-checking-01"
SAVINGS_HASH = "dev-savings-02"


def _synthetic_pl_iban(tail_digits: str) -> str:
    """Compute a valid mod-97 synthetic Polish IBAN from 24 decimal digits."""
    bban = tail_digits.rjust(24, "0")
    rearranged = f"{bban}252100"  # P=25, L=21, check=00
    check = 98 - (int(rearranged) % 97)
    return f"PL{check:02d}{bban}"


CHECKING_IBAN = _synthetic_pl_iban("000000000000000000000001")
SAVINGS_IBAN = _synthetic_pl_iban("000000000000000000000002")


def _load_or_create_credentials(cred_path: Path) -> tuple[str, str]:
    """Read existing credentials or write a fresh 0600 credentials file without printing the password."""
    if cred_path.exists():
        os.chmod(cred_path, 0o600)
        parsed: dict[str, str] = {}
        for line in cred_path.read_text(encoding="utf-8").splitlines():
            if "=" in line:
                key, val = line.split("=", 1)
                parsed[key.strip()] = val.strip()
        user = parsed.get("HESTIA_USER", "")
        password = parsed.get("HESTIA_PASSWORD", "")
        if user and password:
            return user, password

    password = secrets.token_urlsafe(24)
    cred_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = cred_path.with_name(f"{cred_path.name}.{os.getpid()}.tmp")
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(f"HESTIA_USER={TEST_USER}\nHESTIA_PASSWORD={password}\n")
            fh.flush()
            os.fsync(fh.fileno())
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, cred_path)
    return TEST_USER, password


def _run_auth_cli(args: list[str], *, stdin_text: str | None = None) -> None:
    """Invoke ``python -m hestia.auth`` in a detached session so getpass reads stdin when supplied."""
    res = subprocess.run(
        [sys.executable, "-B", "-m", "hestia.auth", *args],
        input=stdin_text,
        text=True,
        capture_output=True,
        start_new_session=True,
        check=False,
    )
    if res.returncode != 0:
        msg = (res.stderr or res.stdout or "auth CLI failed").strip()
        raise RuntimeError(f"hestia.auth {' '.join(args)} failed (rc={res.returncode}): {msg}")


def _ensure_test_user(username: str, password: str) -> None:
    """Idempotently provision an admin + budget-owner user via Hestia's own CLI and cutover APIs."""
    engine, _ = db.init_db()
    if not store_sql.users_db_authoritative():
        existing_json = auth.load_users()
        if username not in existing_json or not auth.verify_password(password, existing_json[username]):
            _run_auth_cli(["add", username, "--role", "admin"], stdin_text=f"{password}\n{password}\n")
        store_sql.cutover_users(engine, auth.load_users())
    else:
        state = store_sql.load_auth_state(username)
        users_map = store_sql.current_users()
        if not state.enabled or state.role is None or not auth.verify_password(password, users_map.get(username, "")):
            _run_auth_cli(["add", username, "--role", "admin"], stdin_text=f"{password}\n{password}\n")
            if state.role and state.role != "admin":
                _run_auth_cli(["role", username, "admin"])
        elif state.role != "admin":
            _run_auth_cli(["role", username, "admin"])

    _run_auth_cli(["activate-authz-compat"])
    _run_auth_cli(["activate-sessions-v2"])
    _run_auth_cli(["budget-owner", username])


def _shift_month(anchor: date, months_ago: int, day: int) -> date:
    """Return ``day`` in the calendar month ``months_ago`` before ``anchor``, clamped to month end and <= anchor."""
    year, month = anchor.year, anchor.month - months_ago
    while month <= 0:
        month += 12
        year -= 1
    max_day = calendar.monthrange(year, month)[1]
    candidate = date(year, month, min(day, max_day))
    return min(candidate, anchor)


def _raw_tx(
    ref: str,
    *,
    amount: str,
    direction: str,
    tx_date: date,
    party_name: str,
    remittance: str,
    mcc: str | None = None,
    counterparty_iban: str | None = None,
) -> dict:
    iso = tx_date.isoformat()
    raw: dict = {
        "entry_reference": ref,
        "transaction_amount": {"amount": amount, "currency": "PLN"},
        "credit_debit_indicator": direction,
        "status": "BOOK",
        "booking_date": iso,
        "value_date": iso,
        "transaction_date": iso,
        "remittance_information": [remittance],
    }
    party_key = "creditor" if direction == "DBIT" else "debtor"
    raw[party_key] = {"name": party_name}
    if counterparty_iban is not None:
        raw[f"{party_key}_account"] = {"iban": counterparty_iban}
    if mcc is not None:
        raw["merchant_category_code"] = mcc
    return raw


def _build_synthetic_ledger(today: date) -> tuple[list[dict], list[dict], date]:
    """Generate ~35 synthetic transactions across the last 2 months for checking and savings."""
    checking_raw: list[dict] = []
    savings_raw: list[dict] = []

    # 1) Monthly salary income (last month & current month)
    checking_raw.append(_raw_tx(
        "dev-sal-m1",
        amount="8500.00",
        direction="CRDT",
        tx_date=_shift_month(today, 1, 1),
        party_name="Synthetic Payroll Ltd",
        remittance="Monthly Salary - Synthetic Payroll",
    ))
    checking_raw.append(_raw_tx(
        "dev-sal-m0",
        amount="8500.00",
        direction="CRDT",
        tx_date=_shift_month(today, 0, 1),
        party_name="Synthetic Payroll Ltd",
        remittance="Monthly Salary - Synthetic Payroll",
    ))

    # 2) Recurring series A (3 months: m-2, m-1, m-0 on min(today.day, 28) so gaps stay in [28, 31] days)
    rec_day = min(today.day, 28)
    for m_ago in (2, 1, 0):
        checking_raw.append(_raw_tx(
            f"dev-stream-m{m_ago}",
            amount="49.99",
            direction="DBIT",
            tx_date=_shift_month(today, m_ago, rec_day),
            party_name="Sample Stream Media",
            remittance="Sample Stream Monthly Subscription",
            mcc="4899",
        ))

    # 3) Recurring series B (upcoming in current month when today.day < 20, or same-day cycle otherwise)
    if today.day < 20:
        cloud_months = (3, 2, 1)
    else:
        cloud_months = (2, 1, 0)
    for idx, m_ago in enumerate(cloud_months):
        checking_raw.append(_raw_tx(
            f"dev-cloud-{idx}",
            amount="29.00",
            direction="DBIT",
            tx_date=_shift_month(today, m_ago, 20),
            party_name="Synthetic Cloud Storage",
            remittance="Synthetic Cloud 200GB Plan",
            mcc="5734",
        ))

    # 4) Recurring utilities (3 monthly occurrences across m-2, m-1, m-0)
    util_day = min(max(today.day - 1, 1), 28) if today.day > 1 else 1
    for m_ago, amt in ((2, "238.40"), (1, "251.10"), (0, "244.80")):
        checking_raw.append(_raw_tx(
            f"dev-power-m{m_ago}",
            amount=amt,
            direction="DBIT",
            tx_date=_shift_month(today, m_ago, util_day),
            party_name="Synthetic Power Co",
            remittance="Synthetic Power Electricity Invoice",
            mcc="4900",
        ))

    # 5) Groceries across last month and current month (includes exact match for Receipt #1)
    grocery_specs = [
        ("dev-mkt-01", 1, 4, "142.50"),
        ("dev-mkt-02", 1, 8, "86.20"),
        ("dev-mkt-03", 1, 13, "210.40"),
        ("dev-mkt-04", 1, 19, "64.80"),
        ("dev-mkt-05", 1, 24, "178.30"),
        ("dev-mkt-06", 1, 28, "95.10"),
        ("dev-mkt-07", 0, 1, "118.90"),
        ("dev-mkt-08", 0, 2, "124.50"),  # linked to confirmed receipt #1
        ("dev-mkt-09", 0, 3, "54.20"),
        ("dev-mkt-10", 0, 10, "162.75"),
    ]
    for ref, m_ago, day, amt in grocery_specs:
        checking_raw.append(_raw_tx(
            ref,
            amount=amt,
            direction="DBIT",
            tx_date=_shift_month(today, m_ago, day),
            party_name="Example Market",
            remittance="CARD PURCHASE EXAMPLE MARKET",
            mcc="5411",
        ))

    # 6) Dining across last month and current month
    dining_specs = [
        ("dev-bistro-01", 1, 6, "42.00"),
        ("dev-bistro-02", 1, 14, "68.50"),
        ("dev-bistro-03", 1, 21, "55.00"),
        ("dev-bistro-04", 1, 27, "92.00"),
        ("dev-bistro-05", 0, 2, "74.00"),  # gets one-off label annotation
        ("dev-bistro-06", 0, 3, "38.50"),
    ]
    for ref, m_ago, day, amt in dining_specs:
        checking_raw.append(_raw_tx(
            ref,
            amount=amt,
            direction="DBIT",
            tx_date=_shift_month(today, m_ago, day),
            party_name="Demo Bistro",
            remittance="CARD PURCHASE DEMO BISTRO",
            mcc="5812",
        ))

    # 7) Transport across last month and current month
    transport_specs = [
        ("dev-transit-01", 1, 5, "22.00"),
        ("dev-transit-02", 1, 12, "35.00"),
        ("dev-transit-03", 1, 22, "44.00"),
        ("dev-transit-04", 0, 1, "110.00"),
        ("dev-transit-05", 0, 3, "18.50"),
    ]
    for ref, m_ago, day, amt in transport_specs:
        checking_raw.append(_raw_tx(
            ref,
            amount=amt,
            direction="DBIT",
            tx_date=_shift_month(today, m_ago, day),
            party_name="Test Transit",
            remittance="TEST TRANSIT PASS",
            mcc="4111",
        ))

    # 8) Refund credit on Groceries
    checking_raw.append(_raw_tx(
        "dev-mkt-refund",
        amount="18.50",
        direction="CRDT",
        tx_date=_shift_month(today, 0, 2),
        party_name="Example Market",
        remittance="REFUND EXAMPLE MARKET",
        mcc="5411",
    ))

    # 9) Internal transfer from checking to savings (last month)
    xfer_date = _shift_month(today, 1, 15)
    checking_raw.append(_raw_tx(
        "dev-xfer-out",
        amount="500.00",
        direction="DBIT",
        tx_date=xfer_date,
        party_name="Example Savings Account",
        remittance="Internal Savings Transfer",
        counterparty_iban=SAVINGS_IBAN,
    ))
    savings_raw.append(_raw_tx(
        "dev-xfer-in",
        amount="500.00",
        direction="CRDT",
        tx_date=xfer_date,
        party_name="Example Checking Account",
        remittance="Internal Savings Transfer",
        counterparty_iban=CHECKING_IBAN,
    ))
    # Savings interest credit
    savings_raw.append(_raw_tx(
        "dev-sav-interest",
        amount="64.25",
        direction="CRDT",
        tx_date=_shift_month(today, 1, 28),
        party_name="Example Synthetic Bank",
        remittance="Monthly Savings Interest",
    ))

    earliest = min(date.fromisoformat(row["booking_date"]) for row in checking_raw + savings_raw)
    return checking_raw, savings_raw, earliest


def _collect_account_snapshot(
    *,
    account_hash: str,
    iban: str,
    balance_name: str,
    balance_amount: str,
    today: date,
    raw_txs: list[dict],
) -> AccountSnapshot:
    collector = MetadataCollector(account={"account_id": {"iban": iban}}, country="PL")
    normalized: list[dict] = []
    for raw in raw_txs:
        tx = normalize_transaction(raw)
        collector.add(raw, tx)
        normalized.append(tx)
    iso = today.isoformat()
    balances = normalize_balances({
        "balances": [
            {
                "name": balance_name,
                "balance_type": "CLBD",
                "reference_date": iso,
                "balance_amount": {"amount": balance_amount, "currency": "PLN"},
            },
            {
                "name": balance_name,
                "balance_type": "ITAV",
                "reference_date": iso,
                "balance_amount": {"amount": balance_amount, "currency": "PLN"},
            },
        ],
    })
    return AccountSnapshot(
        identification_hash=account_hash,
        balances=balances,
        transactions=tuple(normalized),
        bank_metadata=collector.finish(),
    )


def _ensure_display_metadata(sessions, *, owner: str, acct_id: str, acct_hash: str, product: str, suffix: str, now: float) -> None:
    from hestia.db import BudgetAccountDisplay

    with sessions.begin() as session:
        if session.get(BudgetAccountDisplay, acct_id) is not None:
            return
        observed_iso = datetime.fromtimestamp(now, tz=timezone.utc).isoformat(timespec="seconds")
        context = {
            "application_id": APPLICATION_ID,
            "owner": owner,
            "connection_id": CONNECTION_ID,
            "aspsp": {"name": "Example Synthetic Bank", "country": "PL"},
            "identification_hash": acct_hash,
        }
        meta = parse_account_metadata(
            {"product": product, "currency": "PLN", "masked_suffix": suffix, "observed_at": observed_iso},
            now=now,
            context=context,
        )
        apply_account_metadata(session, acct_id, meta, now=now)


def _seed_analytics(
    analytics: BudgetAnalyticsStore,
    views: BudgetAnalyticsViews,
    sessions,
    *,
    owner: str,
    checking_id: str,
    savings_id: str,
    today: date,
) -> dict[str, str]:
    existing_cats = {row["name"]: row["id"] for row in analytics.categories(owner)}
    categories: dict[str, str] = dict(existing_cats)
    for name in ("Salary", "Groceries", "Utilities", "Dining", "Transport", "Entertainment"):
        if name not in categories:
            created = analytics.create_category(owner, name)
            categories[name] = created["id"]

    existing_rules = {
        (row["field"], row["operator"], row["value"], row["kind"]): row
        for row in analytics.rules(owner)
    }
    rule_specs = [
        ("Synthetic Payroll", categories["Salary"], "income", 10),
        ("Example Market", categories["Groceries"], "expense", 20),
        ("Synthetic Power", categories["Utilities"], "expense", 30),
        ("Demo Bistro", categories["Dining"], "expense", 40),
        ("Test Transit", categories["Transport"], "expense", 50),
        ("Sample Stream", categories["Entertainment"], "expense", 60),
        ("Synthetic Cloud", categories["Entertainment"], "expense", 70),
    ]
    for needle, cat_id, kind, priority in rule_specs:
        key = ("counterparty_name", "contains", needle, kind)
        if key not in existing_rules:
            preview = analytics.preview_rule(owner, {
                "rule_id": None,
                "expected_version": 0,
                "field": "counterparty_name",
                "operator": "contains",
                "value": needle,
                "category_id": cat_id,
                "kind": kind,
                "priority": priority,
                "enabled": True,
            })
            analytics.save_rule(owner, preview["preview_id"])

    # Manual annotations: refund classification + one-off labelled dining expense. They and the transfer are tied to
    # the transaction's date, so every seed renews them (annotate changes nothing when they are current).
    from hestia.db import BudgetAnnotation, BudgetTransaction, BudgetTransferDecision

    with sessions() as session:
        refund_ann = session.get(BudgetAnnotation, (checking_id, "dev-mkt-refund"))
        bistro_ann = session.get(BudgetAnnotation, (checking_id, "dev-bistro-05"))
        refund_tx = session.get(BudgetTransaction, (checking_id, "dev-mkt-refund"))
        bistro_tx = session.get(BudgetTransaction, (checking_id, "dev-bistro-05"))
        debit_tx = session.get(BudgetTransaction, (checking_id, "dev-xfer-out"))
        credit_tx = session.get(BudgetTransaction, (savings_id, "dev-xfer-in"))
        existing_xfer = session.scalar(select(BudgetTransferDecision).where(
            BudgetTransferDecision.owner == owner,
            BudgetTransferDecision.debit_account_id == checking_id,
            BudgetTransferDecision.debit_ref == "dev-xfer-out",
            BudgetTransferDecision.credit_account_id == savings_id,
            BudgetTransferDecision.credit_ref == "dev-xfer-in",
        ))
        refund_version = 0 if refund_ann is None else refund_ann.version
        bistro_version = 0 if bistro_ann is None else bistro_ann.version
        xfer_version = 0 if existing_xfer is None else existing_xfer.version
        xfer_fps = None
        if (existing_xfer is None or existing_xfer.status != "accepted") and debit_tx is not None and credit_tx is not None:
            d_val = json.loads(debit_tx.payload_json)
            c_val = json.loads(credit_tx.payload_json)
            xfer_fps = (
                analytics._evidence(session, owner, debit_tx, d_val, financial_fingerprint(d_val))[0],
                analytics._evidence(session, owner, credit_tx, c_val, financial_fingerprint(c_val))[0],
            )

    if refund_tx is not None:
        fp = financial_fingerprint(json.loads(refund_tx.payload_json))
        analytics.annotate(
            owner, checking_id, "dev-mkt-refund",
            mode="manual", category_id=categories["Groceries"], kind="refund",
            expected_version=refund_version, expected_fingerprint=fp,
        )
    if bistro_tx is not None:
        fp = financial_fingerprint(json.loads(bistro_tx.payload_json))
        analytics.annotate(
            owner, checking_id, "dev-bistro-05",
            mode="manual", category_id=categories["Dining"], kind="expense",
            expected_version=bistro_version, expected_fingerprint=fp, label="Example Team Lunch",
        )
    if xfer_fps is not None:
        analytics.decide_transfer(
            owner,
            debit={"account_id": checking_id, "entry_reference": "dev-xfer-out"},
            credit={"account_id": savings_id, "entry_reference": "dev-xfer-in"},
            action="accept",
            expected_version=xfer_version,
            expected_debit_fingerprint=xfer_fps[0],
            expected_credit_fingerprint=xfer_fps[1],
            source="manual",
        )

    # Monthly spending limit on Groceries
    limits = views.spending_limits(owner, today.strftime("%Y-%m"))["limits"]
    if not any(row["category_id"] == categories["Groceries"] and row["currency"] == "PLN" for row in limits):
        analytics.save_spending_limit(
            owner,
            category_id=categories["Groceries"],
            currency="PLN",
            monthly_limit="1800",
            warning_percent=80,
            enabled=True,
            expected_version=0,
        )

    # Scheduled recurring commitment for Forecast
    schedules = views.mortgages(owner)["schedules"]
    if not any(row["label"] == "Synthetic Apartment Lease" for row in schedules):
        analytics.save_mortgage_schedule(
            owner,
            label="Synthetic Apartment Lease",
            amount="1850.00",
            currency="PLN",
            due_day=15,
            start_date=_shift_month(today, 2, 1).isoformat(),
            remind_days_before=5,
            destination_kind="owner_inbox",
            enabled=True,
            expected_version=0,
        )

    return categories


def _confirm_link_payload(parsed: dict, *, account_id: str, entry_reference: str) -> dict:
    presented = hashlib.sha256(entry_reference.encode("utf-8")).hexdigest()
    match = next(
        (
            cand for cand in parsed.get("candidates", [])
            if cand["account_id"] == account_id and cand["entry_reference"] in {entry_reference, presented}
            and cand.get("candidate_token")
        ),
        None,
    )
    if match is None:
        raise RuntimeError(f"Expected matching transaction candidate for {entry_reference}")
    return {
        "account_id": account_id,
        "entry_reference": match["entry_reference"],
        "candidate_token": match["candidate_token"],
    }


def _confirm_values(parsed: dict, *, link: dict | None, payment_method: str | None = None) -> dict:
    draft = parsed["draft"]
    values = {
        key: draft[key]
        for key in (
            "raw_shop_name", "raw_nip", "receipt_kind", "receipt_date", "receipt_time",
            "total_amount", "currency", "payment_method",
        )
    }
    if payment_method is not None:
        values["payment_method"] = payment_method
    values.update({
        "receipt_id": parsed["receipt_id"],
        "expected_version": parsed["version"],
        "link": link,
        "lines": [{key: line[key] for key in LINE_FIELDS} for line in draft["lines"]],
    })
    return values


def _drop_outdated_receipts(receipts: BudgetReceiptStore, *, owner: str, today: date) -> None:
    """Remove this seed's receipts from an earlier day.

    The ledger moves with today's date. A receipt still linked to a moved transaction would reserve it, and the
    receipt for the new date could not be linked.
    """
    current = {
        ("EXAMPLE MARKET", "124.5"): _shift_month(today, 0, 2).isoformat(),
        ("DEMO BISTRO", "46"): _shift_month(today, 0, 1).isoformat(),
        ("EXAMPLE MARKET", "54.2"): today.isoformat(),
    }
    for row in receipts.list(owner, {"limit": 100})["receipts"]:
        expected = current.get((row["raw_shop_name"], row["total_amount"]))
        if expected is not None and (row["receipt_date"] != expected or row["status"] == "needs_review"):
            receipts.delete(owner, {"receipt_id": row["receipt_id"], "expected_version": row["version"]})


def _seed_receipts(
    receipts: BudgetReceiptStore,
    *,
    owner: str,
    checking_id: str,
    today: date,
) -> None:
    existing = receipts.list(owner, {"limit": 100})["receipts"]
    existing_keys = {
        (row["raw_shop_name"], row["receipt_date"], row["total_amount"], row["status"])
        for row in existing
    }

    # 1) Confirmed receipt linked to Example Market card transaction dev-mkt-08 (124.50 PLN)
    linked_date = _shift_month(today, 0, 2).isoformat()
    if ("EXAMPLE MARKET", linked_date, "124.5", "confirmed") not in existing_keys:
        text_1 = (
            f"EXAMPLE MARKET\n"
            f"PARAGON FISKALNY\n"
            f"{linked_date} 11:20\n"
            f"APPLES SYNTHETIC 2 x 12,25 24,50 A\n"
            f"BREAD SAMPLE 2 x 10,00 20,00 A\n"
            f"CHEESE EXAMPLE 2 x 40,00 80,00 A\n"
            f"SUMA PLN 124,50\n"
            f"KARTA PŁATNICZA\n"
        )
        parsed_1 = receipts.parse_text(owner, text_1, source_kind="local_ocr")
        link_1 = _confirm_link_payload(parsed_1, account_id=checking_id, entry_reference="dev-mkt-08")
        receipts.confirm(owner, _confirm_values(parsed_1, link=link_1))

    # 2) Confirmed unlinked cash receipt at Demo Bistro
    cash_date = _shift_month(today, 0, 1).isoformat()
    if ("DEMO BISTRO", cash_date, "46", "confirmed") not in existing_keys:
        text_2 = (
            f"DEMO BISTRO\n"
            f"PARAGON FISKALNY\n"
            f"{cash_date} 13:15\n"
            f"SOUP EXAMPLE 1 x 18,00 18,00 A\n"
            f"PASTA DEMO 1 x 28,00 28,00 A\n"
            f"SUMA PLN 46,00\n"
            f"GOTÓWKA\n"
        )
        parsed_2 = receipts.parse_text(owner, text_2, source_kind="paste")
        receipts.confirm(owner, _confirm_values(parsed_2, link=None, payment_method="cash"))

    # 3) Draft receipt ready for review in Receipts inbox
    draft_date = today.isoformat()
    if ("EXAMPLE MARKET", draft_date, "54.2", "draft") not in existing_keys:
        text_3 = (
            f"EXAMPLE MARKET\n"
            f"PARAGON FISKALNY\n"
            f"{draft_date} 09:45\n"
            f"COFFEE SAMPLE 1 x 34,20 34,20 A\n"
            f"MILK EXAMPLE 2 x 10,00 20,00 A\n"
            f"SUMA PLN 54,20\n"
            f"KARTA PŁATNICZA\n"
        )
        receipts.parse_text(owner, text_3, source_kind="local_ocr")


def main() -> int:
    data_dir = Path(os.environ["HESTIA_DEVSTACK_DATA_DIR"])
    cred_path = data_dir / "credentials"
    month_cfg_path = data_dir / "month-budget-config.json"

    session_secret = os.environ["HESTIA_SESSION_SECRET"].encode("utf-8")
    rule_key_file = os.environ["HESTIA_BUDGET_RULE_KEY_FILE"]

    username, password = _load_or_create_credentials(cred_path)
    _ensure_test_user(username, password)

    now = datetime.now(tz=timezone.utc).timestamp()
    today = min(datetime.now(tz=WARSAW_TZ).date(), datetime.now(tz=timezone.utc).date())
    _, sessions = db.init_db()

    config = BudgetConfig(
        application_id=APPLICATION_ID,
        key_file=rule_key_file,
        connections=(
            ConnectionConfig(
                id=CONNECTION_ID,
                owner=username,
                bank_name="Example Synthetic Bank",
                country="PL",
                session_file=rule_key_file,
                accounts=(CHECKING_HASH, SAVINGS_HASH),
            ),
        ),
    )

    store = BudgetStore(sessions, clock=lambda: now)
    store.configure(config)
    for account in store.accounts(username):
        if not account["selected"]:
            store.set_account_selected(username, account["id"], True, actor=username)

    from hestia.db import BudgetAccount
    with sessions() as session:
        rows = session.scalars(select(BudgetAccount).where(BudgetAccount.owner == username)).all()
        account_ids = {row.identification_hash: row.id for row in rows}
    checking_id = account_ids[CHECKING_HASH]
    savings_id = account_ids[SAVINGS_HASH]

    for acct_id, kind in ((checking_id, "current"), (savings_id, "savings")):
        info = next(row for row in store.accounts(username) if row["id"] == acct_id)
        if info["kind"] != kind or info["kind_confirmed_at"] is None:
            store.confirm_account_kind(username, acct_id, kind, actor=username)

    _ensure_display_metadata(
        sessions, owner=username, acct_id=checking_id, acct_hash=CHECKING_HASH,
        product="Example Checking", suffix="1001", now=now,
    )
    _ensure_display_metadata(
        sessions, owner=username, acct_id=savings_id, acct_hash=SAVINGS_HASH,
        product="Example Savings", suffix="2002", now=now,
    )

    checking_raw, savings_raw, earliest = _build_synthetic_ledger(today)
    checking_snap = _collect_account_snapshot(
        account_hash=CHECKING_HASH,
        iban=CHECKING_IBAN,
        balance_name="Example Checking Balance",
        balance_amount="12450.00",
        today=today,
        raw_txs=checking_raw,
    )
    savings_snap = _collect_account_snapshot(
        account_hash=SAVINGS_HASH,
        iban=SAVINGS_IBAN,
        balance_name="Example Savings Balance",
        balance_amount="28000.00",
        today=today,
        raw_txs=savings_raw,
    )
    receipts = BudgetReceiptStore(
        sessions, clock=lambda: now, cursor_secret=session_secret, extended_matching=True,
    )
    _drop_outdated_receipts(receipts, owner=username, today=today)
    store.commit_snapshot(
        CONNECTION_ID,
        Snapshot(
            valid_until=now + 90 * 86400,
            accounts=(checking_snap, savings_snap),
            date_from=earliest.isoformat(),
            date_to=today.isoformat(),
        ),
    )

    analytics = BudgetAnalyticsStore(
        sessions, clock=lambda: now, cursor_secret=session_secret, rule_key_file=rule_key_file,
    )
    views = BudgetAnalyticsViews(sessions, clock=lambda: now, cursor_secret=session_secret)
    categories = _seed_analytics(
        analytics, views, sessions,
        owner=username, checking_id=checking_id, savings_id=savings_id, today=today,
    )

    _seed_receipts(receipts, owner=username, checking_id=checking_id, today=today)

    month_config = {
        username: {
            "income_category_ids": [categories["Salary"]],
            "income_window_start_day": 1,
        },
    }
    tmp_cfg = month_cfg_path.with_name(f"{month_cfg_path.name}.{os.getpid()}.tmp")
    fd = os.open(tmp_cfg, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(month_config, separators=(",", ":")) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
    except BaseException:
        tmp_cfg.unlink(missing_ok=True)
        raise
    os.chmod(tmp_cfg, 0o600)
    os.replace(tmp_cfg, month_cfg_path)

    receipt_count = len(receipts.list(username, {"limit": 100})["receipts"])
    tx_count = len(checking_raw) + len(savings_raw)
    print(
        f"Seeded user={username!r} (credentials in {cred_path}, mode 0600), "
        f"accounts=2, categories={len(categories)}, transactions={tx_count}, "
        f"receipts={receipt_count}, forecast_schedule=1"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
