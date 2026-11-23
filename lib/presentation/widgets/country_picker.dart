import 'package:flutter/material.dart';

import '../../data/models/radio_country.dart';

class CountryPicker extends StatefulWidget {
  const CountryPicker({super.key, required this.current, required this.load});
  final String current;
  final Future<List<RadioCountry>> Function() load;

  @override
  State<CountryPicker> createState() => _CountryPickerState();
}

class _CountryPickerState extends State<CountryPicker> {
  late final Future<List<RadioCountry>> countries = widget.load();
  String query = '';

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Выберите страну'),
    content: SizedBox(
      width: 360,
      height: 420,
      child: Column(
        children: [
          TextField(
            onChanged: (value) =>
                setState(() => query = value.trim().toLowerCase()),
            decoration: const InputDecoration(
              labelText: 'Поиск страны',
              prefixIcon: Icon(Icons.search),
            ),
          ),
          Expanded(
            child: FutureBuilder<List<RadioCountry>>(
              future: countries,
              builder: (context, snapshot) {
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                final filtered = snapshot.data!
                    .where(
                      (country) =>
                          country.name.toLowerCase().contains(query) ||
                          country.code.toLowerCase().contains(query),
                    )
                    .toList();
                return ListView.builder(
                  itemCount: filtered.length,
                  itemBuilder: (context, index) {
                    final country = filtered[index];
                    final selected = country.code == widget.current;
                    return ListTile(
                      title: Text(country.name),
                      subtitle: Text(country.code.toLowerCase()),
                      selected: selected,
                      trailing: selected ? const Icon(Icons.check) : null,
                      onTap: () => Navigator.of(context).pop(country.code),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
    ],
  );
}
