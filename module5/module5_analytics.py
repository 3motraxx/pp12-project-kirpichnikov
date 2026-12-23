from pathlib import Path
import sys
import pandas as pd


# Определяем расположение программы
if getattr(sys, "frozen", False):
    BASE_DIR = Path(sys.executable).resolve().parent
else:
    BASE_DIR = Path(__file__).resolve().parent

DATA_DIR = BASE_DIR / "data"

START = pd.Timestamp("2026-01-01 00:00:00")
END = pd.Timestamp("2026-04-01 00:00:00")
FEB_START = pd.Timestamp("2026-02-01 00:00:00")
MAR_START = pd.Timestamp("2026-03-01 00:00:00")

MAX_MINUTES = 10080


def load_csv(filename):
    """Загрузка CSV-файла из папки data."""
    path = DATA_DIR / filename

    if not path.exists():
        raise FileNotFoundError(
            f"Не найден файл: {path}\n"
            f"Поместите файл {filename} в папку data."
        )

    return pd.read_csv(path, encoding="utf-8-sig")


def main():
    print("=" * 60)
    print("АНАЛИТИЧЕСКИЙ МОДУЛЬ 5")
    print("=" * 60)

    # Проверка папки с данными
    if not DATA_DIR.exists():
        raise FileNotFoundError(
            f"Не найдена папка с данными: {DATA_DIR}"
        )

    # Загрузка данных
    print("\nЗагрузка исходных данных...")

    sessions = load_csv("Sessions_analytics.csv")
    orders = load_csv("Orders_analytics.csv")
    items = load_csv("Order_items_analytics.csv")
    models = load_csv("Models_analytics.csv")

    print("Все CSV-файлы успешно загружены.")

    # Преобразование дат
    sessions["session_start"] = pd.to_datetime(
        sessions["session_start"]
    )

    orders["order_date"] = pd.to_datetime(
        orders["order_date"]
    )

    # Отбор данных за первый квартал 2026 года
    quarter_sessions = sessions[
        sessions.session_start.ge(START)
        & sessions.session_start.lt(END)
    ].copy()

    quarter_orders = orders[
        orders.order_date.ge(START)
        & orders.order_date.lt(END)
        & orders.status.eq("completed")
    ].copy()

    # Объединение заказов, товаров и моделей
    quarter_items = (
        items.merge(
            quarter_orders[["order_id", "discount_percent"]],
            on="order_id",
            how="inner",
            validate="many_to_one"
        )
        .merge(
            models[["model_id", "category"]],
            on="model_id",
            how="left",
            validate="many_to_one"
        )
    )

    # Расчёт стоимости товарных позиций
    quarter_items["line_total"] = (
        quarter_items.quantity
        * quarter_items.unit_price
        * (1 - quarter_items.discount_percent / 100)
    )


    # 5.1 КОНВЕРСИЯ ПО УСТРОЙСТВАМ

    visitors = (
        quarter_sessions.groupby("device_type")
        .user_id.nunique()
        .rename("unique_visitors")
    )

    buyer_rows = quarter_orders.merge(
        sessions[["session_id", "device_type"]],
        on="session_id",
        how="left",
        validate="many_to_one"
    )

    buyers = (
        buyer_rows.groupby("device_type")
        .user_id.nunique()
        .rename("unique_buyers")
    )

    conversion = pd.concat(
        [buyers, visitors],
        axis=1
    ).fillna(0)

    conversion["conversion_percent"] = (
        conversion.unique_buyers
        / conversion.unique_visitors
        * 100
    )

    conversion_leader = sorted(
        conversion.index[
            conversion.conversion_percent
            .eq(conversion.conversion_percent.max())
        ].tolist()
    )

    # 5.2 ВРЕМЯ ДО ПЕРВОЙ ПОКУПКИ

    first_sessions = (
        sessions.sort_values(["session_start", "session_id"])
        .drop_duplicates("user_id", keep="first")
    )

    first_completed_orders = (
        orders[orders.status.eq("completed")]
        .sort_values(["order_date", "order_id"])
        .drop_duplicates("user_id", keep="first")
    )

    first_purchase = first_completed_orders[
        first_completed_orders.order_date.ge(START)
        & first_completed_orders.order_date.lt(END)
    ].merge(
        first_sessions[
            ["user_id", "session_start", "session_id"]
        ].rename(
            columns={
                "session_id": "first_session_id",
                "session_start": "first_session_start"
            }
        ),
        on="user_id",
        how="left",
        validate="one_to_one"
    )

    first_purchase["minutes_to_purchase"] = (
        first_purchase.order_date
        - first_purchase.first_session_start
    ).dt.total_seconds() / 60

    first_purchase["included_in_sample"] = (
        first_purchase.minutes_to_purchase.between(
            0,
            MAX_MINUTES,
            inclusive="both"
        )
    )

    valid_52 = first_purchase[
        first_purchase.included_in_sample
    ].copy()

    median_52 = valid_52.minutes_to_purchase.median()

    excluded_52 = int(
        (~first_purchase.included_in_sample).sum()
    )

    # 5.3 УДЕРЖАНИЕ ПОЛЬЗОВАТЕЛЕЙ

    january_cohort = first_sessions[
        first_sessions.session_start.ge(START)
        & first_sessions.session_start.lt(FEB_START)
    ][
        ["user_id", "traffic_source", "session_start", "session_id"]
    ].copy()

    february_users = set(
        sessions.loc[
            sessions.session_start.ge(FEB_START)
            & sessions.session_start.lt(MAR_START),
            "user_id"
        ].unique()
    )

    january_cohort["returned_february"] = (
        january_cohort.user_id.isin(february_users)
    )

    retention = january_cohort.groupby(
        "traffic_source"
    ).agg(
        cohort_size=("user_id", "nunique"),
        returned_users=("returned_february", "sum")
    )

    retention["retention_percent"] = (
        retention.returned_users
        / retention.cohort_size
        * 100
    )

    retention_leader = sorted(
        retention.index[
            retention.retention_percent
            .eq(retention.retention_percent.max())
        ].tolist()
    )

    # 5.4 ПОИСК ВЫБРОСОВ

    order_totals = (
        quarter_items.groupby("order_id")
        .line_total.sum()
        .rename("order_total")
        .to_frame()
    )

    q1 = order_totals.order_total.quantile(
        0.25,
        interpolation="linear"
    )

    q3 = order_totals.order_total.quantile(
        0.75,
        interpolation="linear"
    )

    iqr = q3 - q1

    lower_bound = q1 - 1.5 * iqr
    upper_bound = q3 + 1.5 * iqr

    order_totals["without_outlier"] = (
        order_totals.order_total.between(
            lower_bound,
            upper_bound,
            inclusive="both"
        )
    )

    # 5.5 КОРРЕЛЯЦИЯ ПИРСОНА

    pearson_55 = quarter_items.discount_percent.corr(
        quarter_items.quantity,
        method="pearson"
    )

    # 5.6 ПРОДАЖИ ПО КАТЕГОРИЯМ

    category_sales = (
        quarter_items.groupby("category")
        .quantity.sum()
        .sort_values(ascending=False)
        .rename("quantity_sum")
    )

    category_leaders = sorted(
        category_sales.index[
            category_sales.eq(category_sales.max())
        ].tolist()
    )

    average_check = order_totals.order_total.mean()

    print(
        "\nПЕРИОД: [01.01.2026; 01.04.2026), "
        "только completed, если не указано иное"
    )

    print(f"Завершённых заказов: {len(quarter_orders)}")

    print("\n5.1 КОНВЕРСИЯ ПО УСТРОЙСТВАМ\n")
    print(conversion.round(2).to_string())
    print("Лидер(ы):", ", ".join(conversion_leader))

    print("\n5.2 ВРЕМЯ ДО ПЕРВОЙ ПОКУПКИ")
    print(
        f"Медиана: {median_52:.2f} мин; "
        f"выборка: {len(valid_52)}; "
        f"исключено: {excluded_52}"
    )

    print("\n5.3 УДЕРЖАНИЕ\n")
    print(retention.round(2).to_string())
    print("Лидер(ы):", ", ".join(retention_leader))

    print("\n5.4 ВЫБРОСЫ")
    print(
        f"Q1={q1:.2f}; Q3={q3:.2f}; IQR={iqr:.2f}; "
        f"нижняя={lower_bound:.2f}; "
        f"верхняя={upper_bound:.2f}"
    )

    print(
        f"Заказов без выбросов: "
        f"{int(order_totals.without_outlier.sum())} "
        f"из {len(order_totals)}"
    )

    print("\n5.5 КОРРЕЛЯЦИЯ")
    print(
        f"Пирсон: {pearson_55:.3f}; "
        f"строк: {len(quarter_items)}"
    )

    print("\n5.6 КАТЕГОРИИ")
    print(category_sales.to_string())

    print(
        "Лидер(ы):",
        "; ".join(category_leaders),
        "—",
        int(category_sales.max())
    )

    print(
        f"\nДОПОЛНИТЕЛЬНО: "
        f"средний чек = {average_check:.2f}"
    )

    output = BASE_DIR / "module5_results.xlsx"

    with pd.ExcelWriter(
        output,
        engine="openpyxl"
    ) as writer:

        conversion.reset_index().to_excel(
            writer,
            sheet_name="5.1_Конверсия",
            index=False
        )

        first_purchase.to_excel(
            writer,
            sheet_name="5.2_Первая_покупка",
            index=False
        )

        retention.reset_index().to_excel(
            writer,
            sheet_name="5.3_Удержание",
            index=False
        )

        order_totals.reset_index().to_excel(
            writer,
            sheet_name="5.4_Суммы_заказов",
            index=False
        )

        quarter_items.to_excel(
            writer,
            sheet_name="5.5_Строки_выборки",
            index=False
        )

        category_sales.reset_index().to_excel(
            writer,
            sheet_name="5.6_Категории",
            index=False
        )

        pd.DataFrame([
            {
                "average_check": average_check,
                "completed_orders": len(order_totals)
            }
        ]).to_excel(
            writer,
            sheet_name="Доп_средний_чек",
            index=False
        )

    print("\n" + "=" * 60)
    print("АНАЛИТИКА УСПЕШНО ЗАВЕРШЕНА")
    print(f"Excel сохранён: {output}")
    print("=" * 60)


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print("\nОШИБКА ВЫПОЛНЕНИЯ:")
        print(error)
        sys.exit(1)
