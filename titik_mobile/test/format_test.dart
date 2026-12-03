import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/core/format.dart';

void main() {
  test('rupiah memformat ribuan dan negatif', () {
    expect(rupiah(18000), 'Rp18.000');
    expect(rupiah(1100000), 'Rp1.100.000');
    expect(rupiah(0), 'Rp0');
    expect(rupiah(-10000), '−Rp10.000');
  });
  test('parseRupiah mengabaikan non-angka', () {
    expect(parseRupiah('Rp 50.000'), 50000);
  });
  test(
      'ThousandsFormatter mengelompokkan per tiga digit dan membuang non-angka',
      () {
    const f = ThousandsFormatter();
    String run(String t) => f
        .formatEditUpdate(TextEditingValue.empty, TextEditingValue(text: t))
        .text;
    expect(run('14000'), '14.000');
    expect(run('1.400.00'), '140.000');
    expect(run('Rp 2500000'), '2.500.000');
    expect(run('007'), '7');
    expect(run('abc'), '');
    expect(parseRupiah(run('14000')), 14000);
    expect(groupThousands(14000), '14.000');
  });
}
