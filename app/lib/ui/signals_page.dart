// What the beacon's beeps and flashes mean: the same list as in
// docs/quickstart.md, at hand in the field. Keep in step with buzzer.c.

import 'package:flutter/material.dart';

class Signal {
  const Signal(this.sound, this.meaning, {this.loud = false, this.flash = true});

  /// What is heard, in words.
  final String sound;
  final String meaning;
  final bool loud;
  final bool flash;
}

class SignalGroup {
  const SignalGroup(this.title, this.signals);
  final String title;
  final List<Signal> signals;
}

const signalGroups = [
  SignalGroup('Когда подключили аккумулятор дрона', [
    Signal('Один короткий', 'Всё в порядке: батарея маячка заряжена, полётник отвечает'),
    Signal('Два длинных', 'Полётник не отвечает: проверьте провода и MSP на порту', flash: false),
    Signal('Три длинных', 'Батарея маячка разряжена: подержите дрон включённым, она зарядится от него'),
  ]),
  SignalGroup('Тревога', [
    Signal('Тихий чирк каждые 5 с', 'Тревога начинается: через 45 с станет громкой. Если просто выключили пульт раньше дрона — отключите аккумулятор дрона',
        flash: false),
    Signal('Три громких коротких каждые 5 с', 'Тревога: дрон упал или потерян', loud: true),
    Signal('Один громкий раз в минуту', 'Маяк: тревога идёт дольше 45 минут, маячок бережёт батарею', loud: true),
    Signal('Громкий писк дважды в секунду', 'Поиск: команда «Пищать» из приложения или тумблер BEEPER на пульте', loud: true),
  ]),
  SignalGroup('Кнопка маячка', [
    Signal('Один короткий', 'Нажатие принято или телефон привязан. Он же при удержании: на 3-й секунде — отпустите, чтобы открыть привязку; на 8-й — чтобы убрать на хранение'),
    Signal('Два коротких', 'Сделано: тревога выключена или окно привязки открыто на минуту'),
    Signal('Короткий и длинный', 'Маячок уходит на хранение и выключается'),
    Signal('Длинный, затем 1–3 коротких', 'Маячок разбужен кнопкой. Коротких три — батарея полная, два — около половины, один — на полёт хватит, но пора заряжать'),
    Signal('Три длинных', 'Маячок разбужен, но батарея разряжена: зарядите его от дрона'),
  ]),
];

class SignalsPage extends StatelessWidget {
  const SignalsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Что значит сигнал')),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Text(
                'Тихие короткие сигналы — «в порядке» или «сделано», тихие длинные — «нужно внимание», громкие — тревога и поиск. Пока маячок заряжается от дрона, громких нет: все сигналы тихие.',
                style: t.bodyMedium),
          ),
          for (final g in signalGroups)
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                    child: Text(g.title, style: t.titleSmall),
                  ),
                  for (final s in g.signals)
                    ListTile(
                      leading: Icon(s.loud ? Icons.volume_up : Icons.volume_down),
                      title: Text(s.sound),
                      subtitle: Text(s.flash ? '${s.meaning}\nСо вспышкой' : s.meaning),
                      isThreeLine: s.flash,
                    ),
                ]),
              ),
            ),
        ],
      ),
    );
  }
}
