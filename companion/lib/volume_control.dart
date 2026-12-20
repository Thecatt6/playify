import 'package:flutter/material.dart';

/// Keep the text and the two volume buttons on their own row, independent
/// of the other transport buttons, including on narrow Android screens.
class VolumeControl extends StatelessWidget {
  const VolumeControl({super.key, required this.volume, required this.onChange});
  final int volume;
  final ValueChanged<int>? onChange;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      IconButton(
        tooltip: 'Decrease volume',
        icon: const Icon(Icons.volume_down),
        onPressed: onChange == null ? null : () => onChange!((volume - 10).clamp(0, 200).toInt()),
      ),
      Expanded(child: Center(child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text('Volume $volume%', maxLines: 1, softWrap: false),
      ))),
      IconButton(
        tooltip: 'Increase volume',
        icon: const Icon(Icons.volume_up),
        onPressed: onChange == null ? null : () => onChange!((volume + 10).clamp(0, 200).toInt()),
      ),
    ],
  );
}
