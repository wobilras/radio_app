import 'package:flutter_test/flutter_test.dart';
import 'package:radio_app/data/models/radio_station.dart';
import 'package:radio_app/data/station_logo_catalog.dart';

void main() {
  String? logo(String name, {String country = 'RU', String id = 'station'}) =>
      findBundledStationLogo(
        RadioStation(
          stationuuid: id,
          name: name,
          url: 'https://example.test/radio',
          countrycode: country,
        ),
      );

  const examples = {
    'РАДИО ВАНЯ': 'radio_vanya.svg',
    'DFM': 'dfm.webp',
    'Радио Шансон - Radio Shanson': 'radio_shanson.webp',
    'дорожное радио (Dorognoe Radio)': 'dorognoe_radio.svg',
    'Европа плюс': 'europa_plus.svg',
    'Радио «Маяк»': 'mayak.webp',
    'Вести FM (AAC+)': 'vesti_fm.webp',
    'РетроФМ': 'retro_fm.webp',
    'Радио 7 на семи холмах': 'radio_7.svg',
    'Радио Рекорд (основной канал)': 'radio_record.svg',
    'Маруся ФМ': 'marusya_fm.png',
    'Monte Carlo': 'monte_carlo.svg',
    'Радио Ваня Санкт-Петербург 90.6 FM': 'radio_vanya.svg',
    'Европа Плюс (Пермь)': 'europa_plus.svg',
    'Дорожное радио НН': 'dorognoe_radio.svg',
    'Radio DFM Ufa 91,5FM': 'dfm.webp',
    'Радиостация Маяк Москва 128kbs': 'mayak.webp',
    'Ретро ФМ 96.4 FM': 'retro_fm.webp',
    'Радио Monte Carlo 102.1FM': 'monte_carlo.svg',
    'Монтекарло Санкт Петербург': 'monte_carlo.svg',
    'DFM Дискач 90-х': 'dfm_diskach_90s.webp',
    'DFM RUSSIAN DANCE': 'dfm_russian_dance.webp',
    'Радио 7 на семи холмах — Настроение счастья': 'radio_7.svg',
    'Radio Monte Carlo - Bossa Nova': 'monte_carlo.svg',
    'Радио Рекорд Eurodance': 'radio_record.svg',
  };

  for (final MapEntry(key: name, value: file) in examples.entries) {
    test('matches $name', () {
      expect(logo(name), 'assets/station_logos/$file');
    });
  }

  test('matches normalized country codes', () {
    expect(logo('DFM', country: ' ru '), 'assets/station_logos/dfm.webp');
  });

  test('keeps known UUID exceptions available for old favorites', () {
    expect(
      logo(
        'Радио 7 — Настроение счастья',
        country: '',
        id: '519c63f4-b1dd-4c47-ac85-4202e1ee2eb8',
      ),
      'assets/station_logos/radio_7.svg',
    );
    expect(logo('Radio Monte Carlo', country: ''), isNull);
    expect(logo('Radio Monte Carlo', country: 'MC'), isNull);
  });

  test('keeps similar brands and unverified channel names separate', () {
    for (final name in [
      'Дядя Ваня на даче (18+)',
      'Шансон Плюс',
      'Волшебный шансон',
      'Старый Маяк',
      'Ретро Хит',
      'Ретро FM 80е',
      'DFM - Vocal Trance',
      'Радио Монте Карло - Meditation',
      'Radio DFMxyz 101.2 FM',
      'DFM 中文',
      '中文 DFM',
      'Радио Рекорд Утро 101.2 FM',
      'Jazz Monte Carlo',
      '',
    ]) {
      expect(logo(name), isNull, reason: name);
    }
  });
}
