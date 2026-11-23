class RadioCountry {
  const RadioCountry({required this.code, required this.name});

  final String code;
  final String name;

  static String? normalizeCode(String? value) {
    final code = value?.trim().toUpperCase();
    if (code == null ||
        !RegExp(r'^[A-Z]{2}$').hasMatch(code) ||
        code == 'XX' ||
        code == 'ZZ') {
      return null;
    }
    return code;
  }
}
