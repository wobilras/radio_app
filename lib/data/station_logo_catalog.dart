import 'models/radio_station.dart';

String? findBundledStationLogo(RadioStation station) {
  final override = _stationFiles[station.stationuuid.trim().toLowerCase()];
  if (override != null) return '$_assetDirectory/$override';
  if (station.countrycode.trim().toUpperCase() != 'RU') return null;

  final name = _nameTokens
      .allMatches(station.name.toLowerCase().replaceAll('ё', 'е'))
      .map((match) => match.group(0)!.replaceAll(',', '.'))
      .join(' ')
      .replaceFirst(_technicalSuffix, '');
  final channel = _channelFiles[name];
  if (channel != null) return '$_assetDirectory/$channel';

  // Start with the longest alias and only drop whole words from the end.
  for (var end = name.length; end > 0; end = name.lastIndexOf(' ', end - 1)) {
    final file = _brandFiles[name.substring(0, end)];
    if (file == null) continue;

    final suffix = name.substring(end).trimLeft();
    if (suffix.isEmpty ||
        _localities.contains(suffix) ||
        _brandFiles[suffix] == file) {
      return '$_assetDirectory/$file';
    }
  }
  return null;
}

const _assetDirectory = 'assets/station_logos';

final _nameTokens = RegExp(
  r'\d+(?:[.,]\d+)?|[\p{L}\p{N}][\p{L}\p{M}\p{N}]*',
  unicode: true,
);
final _technicalSuffix = RegExp(
  r'(?: (?:\d+(?:\.\d+)? (?:fm|фм|мгц|mhz)|\d+ (?:kbps|kbs|кбит с)|'
  r'aac|mp3|ogg|opus|flac))+$',
);

const _stationFiles = {
  '165eab56-4a14-11e9-a4d7-52543be04c81': 'dfm_diskach_90s.webp',
  '563f5559-105c-11e9-a80b-52543be04c81': 'dfm_russian_dance.webp',
  '519c63f4-b1dd-4c47-ac85-4202e1ee2eb8': 'radio_7.svg',
};

const _channelFiles = {
  'dfm дискач 90 х': 'dfm_diskach_90s.webp',
  'dfm russian dance': 'dfm_russian_dance.webp',
  'радио 7 на семи холмах настроение счастья': 'radio_7.svg',
  'radio monte carlo bossa nova': 'monte_carlo.svg',
  'радио монте карло bossa nova': 'monte_carlo.svg',
  'monte carlo bossa nova': 'monte_carlo.svg',
  'радио рекорд eurodance': 'radio_record.svg',
};

const _brandFiles = {
  'радио ваня': 'radio_vanya.svg',
  'radio vanya': 'radio_vanya.svg',
  'dfm': 'dfm.webp',
  'radio dfm': 'dfm.webp',
  'радио dfm': 'dfm.webp',
  'радио дфм': 'dfm.webp',
  'дфм': 'dfm.webp',
  'радио шансон': 'radio_shanson.webp',
  'шансон радио': 'radio_shanson.webp',
  'radio shanson': 'radio_shanson.webp',
  'дорожное радио': 'dorognoe_radio.svg',
  'dorognoe radio': 'dorognoe_radio.svg',
  'dorozhnoe radio': 'dorognoe_radio.svg',
  'европа плюс': 'europa_plus.svg',
  'europa plus': 'europa_plus.svg',
  'радио маяк': 'mayak.webp',
  'radio mayak': 'mayak.webp',
  'маяк': 'mayak.webp',
  'радиостанция маяк': 'mayak.webp',
  'радиостация маяк': 'mayak.webp',
  'вести fm': 'vesti_fm.webp',
  'вести фм': 'vesti_fm.webp',
  'vesti fm': 'vesti_fm.webp',
  'радио вести fm': 'vesti_fm.webp',
  'радио вести фм': 'vesti_fm.webp',
  'ретро fm': 'retro_fm.webp',
  'ретро фм': 'retro_fm.webp',
  'ретрофм': 'retro_fm.webp',
  'ретроfm': 'retro_fm.webp',
  'retro fm': 'retro_fm.webp',
  'retrofm': 'retro_fm.webp',
  'радио 7 на семи холмах': 'radio_7.svg',
  'радио 7': 'radio_7.svg',
  'radio 7': 'radio_7.svg',
  'радио рекорд': 'radio_record.svg',
  'radio record': 'radio_record.svg',
  'record dance radio': 'radio_record.svg',
  'радио рекорд основной канал': 'radio_record.svg',
  'маруся фм': 'marusya_fm.png',
  'маруся fm': 'marusya_fm.png',
  'marusya fm': 'marusya_fm.png',
  'marusya radio': 'marusya_fm.png',
  'радио маруся фм': 'marusya_fm.png',
  'радио монте карло': 'monte_carlo.svg',
  'монте карло': 'monte_carlo.svg',
  'радио монтекарло': 'monte_carlo.svg',
  'монтекарло': 'monte_carlo.svg',
  'radio monte carlo': 'monte_carlo.svg',
  'радио monte carlo': 'monte_carlo.svg',
  'monte carlo': 'monte_carlo.svg',
};

const _localities = {
  'москва',
  'санкт петербург',
  'спб',
  'нижний новгород',
  'нн',
  'великий новгород',
  'кострома',
  'боровичи',
  'туапсе',
  'самара',
  'тосно',
  'кемерово',
  'вологда',
  'липецк',
  'симферополь',
  'пермь',
  'краснодар',
  'владивосток',
  'владикавказ',
  'уфа',
  'ufa',
  'костомукша',
  'тула',
  'казань',
  'киров',
  'ростов на дону',
  'кузбасс',
};
