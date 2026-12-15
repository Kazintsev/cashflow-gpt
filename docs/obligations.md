# Обязательства и сверка счетов

> ID: obligations · Редакция obligations-v1 · [API](api.md#obligations) · [Схема](schema.md#table-obligation-log)

План меняет календарь и прогноз, а фактическое движение денег регистрирует `finance_command`. Если платёж уже внесён, достаточно связать его с начислением. Перед записью проверь договор, период, сумму, счёт, текущее обеспечение и распределение операции.

## Контракт

`public.obligation_command(p_key text, p_command text, p_args jsonb) returns bigint`

Ключ обозначает одно намерение. При потере ответа повтори тот же ключ с той же командой и JSON. Повтор возвращает прежний ID. Изменённый запрос с занятым ключом отклоняется. У финансовых фактов и планов отдельные журналы ключей. Для групповой операции используй общую транзакцию. Функция работает с правами вызывающей роли и общей транзакционной блокировкой финансовых записей.

| Команда | Обязательные поля | Дополнительные поля и смысл результата |
|---|---|---|
| create_obligation | source_ref, description, amount, event_date, period_start, period_end, living_budget_exempt | account_id, notes. Возвращает ID разового расходного события. source_ref уникален для услуги и периода |
| update_obligation | event_id и нужные изменения | expected_amount, amount, description, event_date, account_id, notes, period_start и period_end вместе. Для неоплаченного события |
| cancel_obligation | event_id, reason | Только planned без оплат и обеспечения. Строка остаётся в истории |
| reconcile_invoice | event_id, invoice_ref, amount, expected_amount, expected_paid, reason | description, event_date, notes, account_id. Период сохраняется. Каждой редакции счёта нужен уникальный invoice_ref |
| link_payment | event_id, transaction_id, amount | Привязывает часть уже записанного расхода. Бюджетный признак должен совпадать. Возвращает ID события |
| create_recurring_rule | name, amount, schedule_type, payment_day, effective_from, living_budget_exempt | account_id, notes, end_date. Уникальное имя. Возвращает ID правила |
| update_recurring_rule | rule_id, effective_from, reason | Можно изменить остальные поля создания. Возвращает новый ID версии. Для окончания серии передай только обязательные поля и stop=true, результатом будет прежний ID |

Суммы — положительные числа RUB с точностью до копейки. Даты — строки YYYY-MM-DD. Флаг living_budget_exempt=true исключает событие из повседневного бюджета. Не передавай пустые строки, null или поля других команд. Реквизиты храни в notes. Читай также notes правила. Журнал obligation_log хранит аргументы, снимки, результат, время и роль БД. Не публикуй его.

## Пример сверки

Вымышленный договор. Параметры с двоеточием привязывает клиент. Выполняй запись только после проверки результата чтения.

```sql
select e.id, e.rule_id, e.period_start, e.period_end, e.event_date, e.amount,
       e.plan_override, s.paid_amount, s.remaining_payment_amount,
       s.cash_still_required, s.derived_status
from public.cash_flow_events e
join public.get_cash_flow_event_state_as_of(now()) s on s.event_id=e.id
where e.id=:event_id;

select * from public.cash_flow_event_funding
where cash_flow_event_id=:event_id or transaction_id=:transaction_id;

select public.obligation_command(:key,'reconcile_invoice',
  jsonb_build_object('event_id',:event_id,'expected_amount',800,
    'expected_paid',200,'amount',750,'invoice_ref','demo-workshop-period-a-v1',
    'reason','Уточнение начисления по счёту'));
```

При оплате 200 остаток к оплате составит 550. Повторно запроси состояние, а для размера резерва проверь cash_still_required. При освобождении от доплаты можно уточнить сумму до подтверждённой оплаты, если это позволяет обеспечение. Ошибочная привязка, переплата или возврат требуют отдельной сверки. Команда не удаляет платёж и не возвращает деньги.

## Правила и ограничения

- monthly принимает 1–31, причём 31 означает последний день. weekly принимает 1–7 с понедельника. end_date включительна.
- Указывай первое число для изменения месячного графика и понедельник для смены недельного на недельный. Дата новой версии должна быть позже начала прежней и внутри её срока. Для изменения первого начисления можно уточнить отдельное событие и сменить версию со следующего периода.
- Поддерживаются регулярные расходные правила fixed_amount и fixed_weekly_obligation без кредита и переноса выходных. Для кредитных графиков и доходов используй профильные механизмы.
- Смена версии отменяет будущие обычные планы старой версии. Оплаты, обеспечение, отмены и индивидуальные исправления в затронутом диапазоне блокируют массовую замену. Сначала сверь эти события или выбери более позднюю границу.
- Индивидуальная правка ставит plan_override для события целиком. Генератор сохраняет его при повторном запуске. Для автоотмены префикс ключа должен совпадать с типом источника. За пределами текущего горизонта строки появятся при расширении генерации.
- Для защиты от смысловых дублей используй стабильные ключи договора и периода. Разные ключи одного и того же документа автоматически распознаются не всегда.

[Тесты в отдельной базе](testing.md) · [Перенос и резервирование](portability.md)
