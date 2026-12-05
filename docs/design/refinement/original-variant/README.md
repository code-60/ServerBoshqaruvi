# Авторский вариант ServerBoshqaruvi — DESIGN-04

Предложение от 06.12.2026. Компоновка уже согласована. Владелец запросил самостоятельный внешний вид на основе общих идей исходных референсов. Контекст выбора сервера задаёт карта, а в рабочей области его поддерживают постоянная навигация и плотные данные.

## Главная и «Обзор»

- [Главная](home.png). Чернильная карта с географической сеткой и ромбовидными метками. У выбранного сервера карточка и метка обозначены одним янтарным акцентом. Выноска показывает имя и страну. Правая колонка служит рабочим списком с отдельным входом для каждой записи.

- [Обзор](overview.png). Слева остаются разделы сервера, справа единый контент. Три значения нагрузки читаются в крупной карточке слева. Справа друг над другом располагаются память и диск с линейными индикаторами. Ниже размещена таблица процессов. Тёплый цвет обозначает выбор или основной показатель, шалфейный — подтверждённое состояние.

## Правила оформления

| Назначение | Тёмная палитра |
| --- | --- |
| Холст и карта | Чернильный #171522 |
| Плоскость панели | Сливово-серый #22202D |
| Выделенная поверхность | Тёплый графит #2C2836 |
| Тонкие границы | Лавандово-серый #393448 |
| Основной текст | Светлый #F6F0E9 |
| Вторичный текст | Лавандовый #B8AEC5 |
| Выбор и основное действие | Янтарный #EDB574 |
| Подтверждённый статус | Шалфейный #A9CBAF |

- Единый знак в верхней панели составлен из двух скоб и двух коротких горизонтальных планок. Для реализации используем геометрию знака с главной. Ромб служит отличительной формой метки.

- На карте используются существующие локальные данные. Наглядность достигается контуром метки, выноской и связанным выделением в списке. География и показатели на концептах демонстрационные.

- Нагрузка показана за 1, 5 и 15 минут. Линейные шкалы памяти и диска показывают долю занятого объёма. При уменьшении ширины метрики перестраиваются последовательно, с сохранением подписей и значений.

- При утверждении проверить обе цветовые схемы, минимальный размер окна и видимость фокуса. Эти макеты показывают тёмную тему. Выделенная строка различима по фону и форме акцента, статус сопровождается текстом.

## Генерация

Использован встроенный ImageGen с единым описанием палитры, знака и типографики. Референсы использованы при постановке идеи. Изображения макетов сгенерированы по текстовому описанию.

### Главная

```text
Use case: ui-mockup. Design an original art-directed native macOS window for ServerBoshqaruvi, a personal Linux server administration application. Present a straight-on single window filling the wide 3:2 image, crisp and realistic macOS typography and titlebar traffic lights, no monitor or marketing presentation. Distinct visual identity across the app: charcoal-plum ink #171522, raisin-gray upper surface #22202D, fine lavender-gray keylines #393448, raised warm graphite #2C2836, parchment text #F6F0E9, softly desaturated lavender secondary labels #B8AEC5. Muted warm copper/amber #EDB574 only for selection, primary action and tiny map accents. Quiet sage #A9CBAF for verified status. The character should feel tactile but precise: layered matte fields, subtle micro-grain only in the map or header background if needed, a little angled beveled geometry in the brand mark and map pins, finely ruled data separators, controlled, luminous hierarchy of type. Create a simple original app emblem of two little nested bracket-like shapes holding two small horizontal rack bars, in a dark tile with amber lines, as a small left toolbar mark. SF Pro-like typography, tabular numerals and controlled use of monospace. Let the craft show in human-scale details. Use proper Russian labels exactly as specified, preserve utilitarian logic. Grounded, elegant, specific, elaborate where it helps. Avoid electric blue, literal dashboard imitation, perimeter neon, glossy 3D, ring gauges, red alarm aesthetic, promotional captions, irrelevant badges, fake history, copied product logos, crowding, or enormous hero text. All data are fictitious.
The approved macOS home layout retains the map on the left ~68% and a distinct server list on the right ~32%. Top unified toolbar native traffic lights, small original emblem, heading "Серверы", a convenient "Поиск" field and compact warm amber "Добавить сервер" button with plus icon. The map is a sophisticated cartographic field focusing on Europe across Central Asia, as geographer-drawn matte muted purple-grey land, fine hand-calibrated coastlines and soft geographic neatline divisions, near-black plum ocean and faint latitude/longitude graticule. Build atmosphere with layered ink richness and carefully spaced contours, not luminous borders. Use newly designed small lozenge diamond pins with amber or soft cream center, connected for active selection by a thin architectural elbow leader ending in a modest anchored dark label "Веб-сервер" over "Германия". Use subdued captions "Финляндия", "Узбекистан" at their pins; selected marker has finely doubled outline. No huge country glow. Discreet plus minus control and tiny "Natural Earth" below map. In the right area "Мои серверы" with open space below three carefully aligned distinct rows. Selected server row has tinted warm graphite fill, fine warm accent edge and a main outlined action with amber typographic label. Two compact quiet rows separated by hairline horizontal seams. Exact contents: "Веб-сервер" / "Германия" / "192.0.2.24" / "Войти"; "Бэкапы" / "Финляндия" / "198.51.100.18" / "Войти"; "Тестовый" / "Узбекистан" / "203.0.113.12" / "Войти". No dashboard metrics on Home. All labels legible.
```

### Обзор

```text
Use case: ui-mockup. Design an original art-directed native macOS window for ServerBoshqaruvi, a personal Linux server administration application. Present a straight-on single window filling the wide 3:2 image, crisp and realistic macOS typography and titlebar traffic lights, no monitor or marketing presentation. Distinct visual identity across the app: charcoal-plum ink #171522, raisin-gray upper surface #22202D, fine lavender-gray keylines #393448, raised warm graphite #2C2836, parchment text #F6F0E9, softly desaturated lavender secondary labels #B8AEC5. Muted warm copper/amber #EDB574 only for selection, primary action and tiny map accents. Quiet sage #A9CBAF for verified status. The character should feel tactile but precise: layered matte fields, subtle micro-grain only in the map or header background if needed, a little angled beveled geometry in the brand mark and map pins, finely ruled data separators, controlled, luminous hierarchy of type. Create a simple original app emblem of two little nested bracket-like shapes holding two small horizontal rack bars, in a dark tile with amber lines, as a small left toolbar mark. SF Pro-like typography, tabular numerals and controlled use of monospace. Let the craft show in human-scale details. Use proper Russian labels exactly as specified, preserve utilitarian logic. Grounded, elegant, specific, elaborate where it helps. Avoid electric blue, literal dashboard imitation, perimeter neon, glossy 3D, ring gauges, red alarm aesthetic, promotional captions, irrelevant badges, fake history, copied product logos, crowding, or enormous hero text. All data are fictitious.
The approved workspace layout has one native toolbar, persistent slim left navigation, and spacious content right. In the toolbar show the same little app emblem, "Серверы" back, "Веб-сервер", sage dot with "Подключено", and "Отключить". Sidebar exact six items with thin icons "Обзор" (selected using quiet amber tint and lozenge accent), "Сайты", "Базы данных", "Файлы", "Бэкапы", "SSL". Right content title "Обзор", then "Ubuntu 24.04.5 LTS · 7 дней 4 часа", small "Обновить" on right. Design main data row as an asymmetric 58/42 arrangement. Left tall matte blackberry panel "Нагрузка" with three meticulously spaced typographic measurements. Large cream "0,42" with "1 мин", and "0,37" with "5 мин", and "0,31" with "15 мин", distinguished by label/sizes, fine vertical separators and understated warm amber emphasis on first measurement. These are three comparable samples, no time-series plots. Right two tactile compact stacked bands, "Память" / "2,6 из 8 ГБ" / "33%" and "Диск" / "38 из 80 ГБ" / "48%". Show fine linear segmented utilization tracks: pearl or copper fill over plum-grey remaining proportion, clean calibrated visual values. At lower right content has full-width "Процессы" table, precisely aligned rows "Nginx", "Apache", "MySQL", each with muted sage dot and "Обнаружен". Fine divider rules, no unsupported version numbers. A small "Обновлено в 14:32" below. Editorial eye for beautiful proportional difference between calm labels, bold measurements and subtle seams. No round gauges or extra branding over the content.
```
