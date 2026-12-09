import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:digimail/db.dart';
import 'package:digimail/mail/imap_backend.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Il blocco segnalato il 09.12.2026: rientrando nell'app la rotella gira e poi
/// esce «Questa email non si riesce a leggere», finché l'app non viene chiusa del tutto.
/// La prima prova mostra il meccanismo; le altre due controllano che l'app non possa più causarlo.
///
/// Il lavoro in sottofondo (Workmanager) apre una sua connessione all'archivio. Se Android lo
/// ferma a metà di una scrittura, la libreria non chiude quella connessione e la scrittura
/// resta aperta: tutte le scritture della schermata trovano l'archivio occupato.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('digimail_archivio_');
    await databaseFactory.setDatabasesPath(dir.path);
    await Db.i.db;
  });
  tearDownAll(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test(
    'una scrittura lasciata aperta dal sottofondo blocca l\'archivio finché l\'app non si chiude',
    () async {
      // La schermata: l'archivio vero dell'app, aperto come sul telefono (WAL, attesa di 8 secondi).
      await Db.i.setStatus(1, lastSync: 1);

      // Il lavoro in sottofondo: un'altra connessione allo stesso archivio, fermata a metà
      // di una scrittura (inizio senza fine), come quando Android distrugge il lavoro.
      final sottofondo = await openDatabase(
        p.join(dir.path, 'digimail.db'),
        singleInstance: false,
      );
      await sottofondo.execute('BEGIN IMMEDIATE');
      await sottofondo.rawInsert(
        'INSERT OR IGNORE INTO acc_status(account_id) VALUES(99)',
      );

      // Si rientra nell'app: la schermata prova a salvare e trova l'archivio occupato.
      Future<(Object?, int)> salva() async {
        final t = Stopwatch()..start();
        try {
          await Db.i.setStatus(1, lastSync: 2);
          return (null, t.elapsedMilliseconds);
        } catch (e) {
          return (e, t.elapsedMilliseconds);
        }
      }

      final (primo, attesa1) = await salva();
      expect(primo, isNotNull, reason: 'la scrittura doveva trovare l\'archivio occupato');
      expect(attesa1, greaterThan(7000), reason: 'prima di arrendersi aspetta 8 secondi');
      expect(
        friendlyError(primo!),
        "L'archivio dell'app è occupato, riprova tra qualche secondo.",
        reason: 'prima usciva «Questa email non si riesce a leggere»: non era vero',
      );

      // Non passa da solo: anche il tentativo dopo resta bloccato.
      final (secondo, _) = await salva();
      expect(secondo, isNotNull, reason: 'il blocco non si scioglie da solo');

      // Si chiude l'app del tutto: la connessione del sottofondo sparisce e torna tutto a posto.
      await sottofondo.close();
      final (terzo, attesa3) = await salva();
      expect(terzo, isNull, reason: 'chiusa la connessione rimasta aperta, si salva di nuovo');
      expect(attesa3, lessThan(2000));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test("nel codice dell'app non c'è nessuna scrittura in tre mosse", () {
    // transaction() e commit() aprono, scrivono e chiudono con tre chiamate separate:
    // fermate a metà lasciano l'archivio occupato. Si usano solo _lotto e _salva di Db.
    final trovate = <String>[];
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final righe = f.readAsLinesSync();
      for (var i = 0; i < righe.length; i++) {
        final r = righe[i];
        if (r.trimLeft().startsWith('//')) continue;
        if (r.contains('.transaction(') || r.contains('.commit(')) {
          trovate.add('${f.path}:${i + 1}');
        }
      }
    }
    expect(trovate, isEmpty);
  });

  test("dopo ogni salvataggio l'archivio è libero per l'altro motore", () async {
    final altro = await openDatabase(p.join(dir.path, 'digimail.db'), singleInstance: false);
    addTearDown(altro.close);

    Future<void> libero(String dopo) async {
      // Se una scrittura fosse rimasta aperta, questa partenza darebbe «occupato».
      await altro.execute('BEGIN IMMEDIATE');
      await altro.execute('COMMIT');
    }

    await Db.i.setStatus(1, lastSync: 5);
    await libero('stato della casella');
    expect((await Db.i.status(1))!['last_sync'], 5);

    await Db.i.setSeen(1, 'INBOX', [1, 2, 3], true);
    await libero('letto');
    await Db.i.setFlagged(1, 'INBOX', [1, 2, 3], true);
    await libero('stella');
    await Db.i.markMoved(1, ['<a@b>']);
    await libero('spostate');
    await Db.i.reorderAccounts([1]);
    await libero('ordine caselle');
    await Db.i.removeAccount(1);
    await libero('casella tolta');
    expect(await Db.i.status(1), isNull);
  });
}
