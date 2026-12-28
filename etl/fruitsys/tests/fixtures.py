"""Realistic FruitSys HTML/JSON mock fixtures (including live-verified wire payloads) for offline pytest runs."""

from __future__ import annotations

# Realistic panique/php-login-advanced login HTML padded to exactly 2,476 bytes
_LOGIN_HTML_BODY = """<!DOCTYPE html>
<html lang="hu">
<head>
  <meta charset="utf-8" />
  <title>php-login-advanced</title>
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <link rel="stylesheet" href="css/style.css" />
</head>
<body>
<div class="login-wrapper">
  <h1>FruitSys Raktár Bejelentkezés</h1>
  <form method="post" action="index.php" name="loginform" id="loginform">
    <label for="user_name">Felhasználónév</label>
    <input id="user_name" type="text" name="user_name" required />
    <label for="user_password">Jelszó</label>
    <input id="user_password" type="password" name="user_password" autocomplete="off" required />
    <input type="checkbox" id="user_rememberme" name="user_rememberme" value="1" />
    <label for="user_rememberme">Emlékezz rám</label>
    <input type="submit" name="login" value="Bejelentkezés" />
  </form>
</div>
<!-- """
_LOGIN_HTML_TAIL = """ -->
</body>
</html>
"""
_PAD_LEN = 2476 - len(_LOGIN_HTML_BODY.encode("utf-8")) - len(_LOGIN_HTML_TAIL.encode("utf-8"))
LOGIN_HTML_2476 = _LOGIN_HTML_BODY + ("x" * max(0, _PAD_LEN)) + _LOGIN_HTML_TAIL

AUTHENTICATED_INDEX_HTML = """<!DOCTYPE html>
<html lang="hu">
<head><meta charset="utf-8" /><title>FruitSys Raktár</title></head>
<body>
  <nav id="sidebar">
    <ul>
      <li><a href="munkanapok.php">Munkanapok</a></li>
      <li><a href="szamlalista20.php">Számla lista</a></li>
      <li><a href="fizetesbontas.php">Pénznemenkénti forgalom</a></li>
      <li><a href="termek_forgalomfr.php">Termék forgalom</a></li>
      <li><a href="ertekesites_csatornankent.php">Értékesítés csatornánként</a></li>
      <li><a href="amozgas.php">Alapanyag mozgás</a></li>
      <li><a href="keszlet.php">Készlet</a></li>
    </ul>
  </nav>
</body>
</html>
"""

# Live-verified HTML Kendo `dataSource.data` page fixture (raktarak.php / szallitok.php / beszerzesiarlista.php)
RAKTARAK_KENDO_HTML = """<!DOCTYPE html>
<html lang="hu"><body>
<div id="grid"></div>
<script>
jQuery(function(){
  jQuery("#grid").kendoGrid({
    "dataSource": {
      "schema": {"model": {"fields": {"raktarid": {"type": "number"}}}},
      "data": [
        {"raktarid": 2, "raktarnev": "Bistro Raktár", "cim": "Széll Kálmán tér", "tipus": "0", "aktiv": "1"},
        {"raktarid": 3, "raktarnev": "Tigris Raktár", "cim": "Kazinczy u.", "tipus": "0", "aktiv": "1"},
        {"raktarid": 5, "raktarnev": "Neo Raktár", "cim": "Kiraly u.", "tipus": "0", "aktiv": "1"},
        {"raktarid": 7, "raktarnev": "TiKk Raktár", "cim": "Központi", "tipus": "0", "aktiv": "1"},
        {"raktarid": 11, "raktarnev": "Time Out Market", "cim": "Corvin", "tipus": "0", "aktiv": "1"}
      ]
    },
    "sortable": true
  });
});
</script>
</body></html>"""

# Live-verified keszlet.php `var griddata = [...]` using exact live keys:
# alapanyagcsoportnev, alapanyagnev, cikkszam, kiszerelesnev, afa_ertek, keszleten, raktarnev,
# fifoar, utolsoar, elszamoloar, alapanyag_id, ertek, utertek
KESZLET_HTML_SAMPLE = r"""<!DOCTYPE html>
<html lang="hu">
<head><meta charset="utf-8" /><title>Készlet - FruitSys</title></head>
<body>
<form method="post" action="keszlet.php" id="filterForm">
  <input type="text" id="ido" name="ido" value="2026-12-26 23:59" />
  <input type="hidden" id="storage" name="storage" value="" />
  <input type="hidden" id="date" name="date" value="" />
  <input type="hidden" id="kiszt" name="kiszt" value="0" />
  <input type="hidden" id="raktarankent" name="raktarankent" value="1" />
</form>
<div id="grid"></div>
<script>
  $("#ido").kendoDateTimePicker({ format: "yyyy-MM-dd HH:mm:ss" });
  var griddata = [
    {
      "raktarid": 2,
      "raktarnev": "Bistro Raktár",
      "alapanyag_id": 101,
      "alapanyagnev": "Ramen tészta [friss]; 160g/adag",
      "alapanyagcsoportnev": "Tészták",
      "kiszerelesnev": "kg",
      "keszleten": "24,50",
      "fifoar": "1 250,00",
      "elszamoloar": "1 200,50",
      "utolsoar": "1 300,00",
      "ertek": "29 412,25",
      "afa_ertek": "27"
    },
    {
      "raktarid": 11,
      "raktarnev": "Time Out Market",
      "alapanyag_id": 102,
      "alapanyagnev": "Sertés császár [Time Out]; extra",
      "alapanyagcsoportnev": "Húsok",
      "kiszerelesnev": "kg",
      "keszleten": "18,00",
      "fifoar": "2 400,00",
      "elszamoloar": "2 350,00",
      "utolsoar": "2 450,00",
      "ertek": "42 300,00",
      "afa_ertek": "5"
    },
    {
      "raktarid": 5,
      "raktarnev": "Neo Raktár",
      "alapanyag_id": 103,
      "alapanyagnev": "Sáfrány [teszt \"idézőjel\"]",
      "kiszerelesnev": "g",
      "keszleten": "10,00",
      "elszamoloar": "120,00",
      "ertek": "1 200,00"
    },
    {
      "raktarid": 7,
      "raktarnev": "TiKk Raktár",
      "alapanyag_id": 104,
      "alapanyagnev": "Wagyu marha",
      "kiszerelesnev": "kg",
      "keszleten": "600,00",
      "elszamoloar": "5 000,00",
      "ertek": "3 000 000,00"
    },
    {
      "raktarid": 3,
      "raktarnev": "Tigris Raktár",
      "alapanyag_id": 105,
      "alapanyagnev": "Újhagyma",
      "kiszerelesnev": "kg",
      "keszleten": "-150,50",
      "elszamoloar": "900,00",
      "ertek": "0,00"
    },
  ];
  $("#grid").kendoGrid({ dataSource: { data: griddata } });
</script>
</body>
</html>
"""

SZAMLALISTA20_HONAPOK_HTML = r"""<!DOCTYPE html>
<html lang="hu"><body><script>
var honapok = {
  "1": {
    "honapcim": "December",
    "ev": "2026",
    "honap": "12",
    "munkanapok": [
      {"nyitas_ido": "2026-12-08 11:00:13", "nyitzar": "2026-12-08 11:00:13", "munkanapid": "100002280", "nap": "8"},
      {"nyitas_ido": "2026-12-07 11:09:54", "nyitzar": "2026-12-07 11:09:54 - 2026-12-07 22:00:41", "munkanapid": "100002278", "nap": "7"},
      {"nyitas_ido": "2026-12-06 11:01:38", "nyitzar": "2026-12-06 11:01:38 - 2026-12-06 20:14:26", "munkanapid": "100002276", "nap": "6"}
    ]
  },
  "2": {
    "honapcim": "December",
    "ev": "2026",
    "honap": "12",
    "munkanapok": [
      {"nyitas_ido": "2026-12-08 10:08:57", "nyitzar": "2026-12-08 10:08:57", "munkanapid": "100002199", "nap": "8"},
      {"nyitas_ido": "2026-12-07 09:43:22", "nyitzar": "2026-12-07 09:43:22 - 2026-12-07 21:47:10", "munkanapid": "100002197", "nap": "7"}
    ]
  }
};
</script></body></html>"""

REAL_SAMPLE_RECEIPT_WOLT = {
    "unev": "Üzletvezető",
    "datum": "2026-12-07 21:43:50",
    "gep_id": "2",
    "kiadas": "",
    "userid": "100000001",
    "koltseg": "0",
    "kezdoido": "2026-12-07 21:02:14",
    "nktakrsz": "07C9001100093025",
    "ugyfelid": None,
    "afa1_1_27": 13934,
    "afa5_1_27": 4605,
    "asztalnev": "Házhozszállítás - Wolt",
    "szamlakid": "100093025",
    "helyszinid": "16",
    "kedvezmeny": 1501,
    "nyitvatime": "00:41:36",
    "nyomtatkep": (
        "~1x~100~7530~Delivery Vörös Leves  adag\r\n"
        "~1x~100~~   Sprite (990)\r\n"
        "~1x~100~1490~Delivery Koreai Kimcsi adag\r\n"
        "~1x~100~7530~Delivery Vörös Leves  adag\r\n"
        "~1x~100~~   Coca Cola (990)\r\n"
        "~1x~100~3490~Delivery Sertés Batyu adag\r\n"
        "~~100~-1501~Discount"
    ),
    "roomnumber": "",
    "szemelyzet": None,
    "szervizdij": 0,
    "vendegszam": "1.00",
    "vipcsoport": "",
    "vipszemely": None,
    "helyszinnev": "Házhozszállítás",
    "tranusernev": None,
    "felutouserek": "Üzletvezető",
    "vipcsoportid": None,
    "netto_koltseg": "0",
    "borravaloosszeg": "0",
    "elonyugta_nyomdb": "",
    "kesobbfizetdatum": "",
    "szamla_vegosszeg": "18539",
    "tranzakcio_tipus": "",
    "bk_tranzakcioszam": None,
    "prior_tranzakcioszam": "",
}

REAL_SAMPLE_RECEIPT_DINEIN = {
    "unev": "Üzletvezető",
    "datum": "2026-12-07 21:31:36",
    "gep_id": "2",
    "kiadas": "00:12:28",
    "userid": "100000001",
    "koltseg": "0",
    "afa1_1_5": 11870,
    "kezdoido": "2026-12-07 20:36:47",
    "nktakrsz": "07C9001100093024",
    "ugyfelid": None,
    "afa2_1_27": 2480,
    "asztalnev": "R42",
    "szamlakid": "100093024",
    "helyszinid": "1",
    "kedvezmeny": 0,
    "nyitvatime": "00:54:49",
    "nyomtatkep": (
        "~1x~100~3990~Wonton leves adag\r\n"
        "~1x~100~3990~Arany Csirke Leves adag\r\n"
        "~1x~100~900~Extra Ramen tészta adag\r\n"
        "~1x~100~2990~Házi Sertéses batyu adag\r\n"
        "~1x~100~990~Coca Cola 0,33l\r\n"
        "~1x~100~1490~Asahi csapolt 0,5l"
    ),
    "szervizdij": 0,
    "vendegszam": "4.00",
    "helyszinnev": "Haz",
    "felutouserek": "Üzletvezető",
    "borravaloosszeg": "718",
    "szamla_vegosszeg": "14350",
    "bk_tranzakcioszam": "TEYAtr_01a25234-474f-763a-afbd-d11335bab841",
    "prior_tranzakcioszam": "1210/00035/A23471419",
}

DISCOVERY_PAGE_MUNKANAPOK = """<html><body><script>
$.ajax({ url: "munkanapvalasztas_munkanapfeltolt.php", type: "POST" });
</script></body></html>"""

DISCOVERY_PAGE_SZAMLALISTA = """<html><body><script>
$("#grid").kendoGrid({
  dataSource: {
    transport: {
      read: { url: "szamlalista20_master.php" }
    }
  }
});
</script></body></html>"""

DISCOVERY_PAGE_FIZETESBONTAS = """<html><body><script>
$("#grid").kendoGrid({
  dataSource: { transport: { read: { url: "fizetesbontas_master.php" } } }
});
</script></body></html>"""

DISCOVERY_PAGE_TERMEKFORGALOM = """<html><body><script>
$("#grid").kendoGrid({
  dataSource: { transport: { read: { url: "termek_forgalomfr_master.php" } } }
});
</script></body></html>"""

DISCOVERY_PAGE_CSATORNA = """<html><body><script>
$("#grid").kendoGrid({
  dataSource: { transport: { read: { url: "zaras/ertekesites_csatornankent.php" } } }
});
</script></body></html>"""

DISCOVERY_PAGE_MOZGAS = """<html><body><script>
$("#grid").kendoGrid({
  dataSource: { transport: { read: { url: "amozgas_master.php" } } }
});
</script></body></html>"""
