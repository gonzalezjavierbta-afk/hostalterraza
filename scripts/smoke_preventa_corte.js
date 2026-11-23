'use strict';
/* =====================================================================
   smoke_preventa_corte.js - Test de regresion PERMANENTE del corte de
   preventa por evento (contrato content.boletos.preventa_hasta).

   Tecnica: se lee admin.html del disco y se EXTRAEN los helpers reales del
   wizard/Panel (`_prevNormalizarCorte` .. `_prevBuildBoletos`), sin copiarlos.
   Se evaluan en un contexto vm con un DOM minimo (getElementById) para no
   depender del navegador. Si el archivo cambia de forma incompatible, este
   smoke falla: es su proposito.

   Cubre:
     1-3   normalizacion del formulario (fecha+hora, hora vacia, hora invalida)
     4-6   lectura de config_landing (ISO, string JSON anidado, basura)
     7-10  resolucion del corte por evento (contenido, evento_inicio, fecha+hora,
           legado DD/MM/YYYY)
     11-14 decision de compra preventa (estricto, tipo, sin corte)
     15-16 construccion del objeto boletos (con corte / vacio)
     17-18 agregacion del Panel (pago_prev/pago_taq, evento sin corte)

   Uso: node scripts/smoke_preventa_corte.js
   Salida: N/N y exit 0 si todo pasa, exit 1 si algo falla.
   ===================================================================== */

var fs = require('fs');
var path = require('path');
var vm = require('vm');

var HTML = path.join(__dirname, '..', 'admin.html');
var INICIO = 'function _prevNormalizarCorte';
var FIN = 'function _buildConfigLanding';

function fallar(msg) {
    throw new Error(msg);
}

/* ---------------------------------------------------------------------
   Extraccion de los helpers reales desde admin.html
   --------------------------------------------------------------------- */
function extraerHelpers() {
    var src = fs.readFileSync(HTML, 'utf8');
    var i = src.indexOf(INICIO);
    var j = src.indexOf(FIN, i);
    if (i < 0) fallar('admin.html no contiene ' + INICIO);
    if (j < 0 || j <= i) fallar('admin.html no contiene el cierre ' + FIN);
    return src.slice(i, j);
}

/* DOM minimo: getElementById(id).value desde un mapa. */
function contextoCorte(helpers, valores) {
    var mapa = valores || {};
    var doc = {
        getElementById: function (id) {
            if (Object.prototype.hasOwnProperty.call(mapa, id)) {
                return { value: mapa[id] };
            }
            return null;
        }
    };
    var ctx = { document: doc, console: console };
    vm.createContext(ctx);
    vm.runInContext(helpers, ctx, { filename: 'admin.html#preventa' });
    return ctx;
}

/* ---------------------------------------------------------------------
   Casos
   --------------------------------------------------------------------- */
function run() {
    var helpers = extraerHelpers();
    var ctx = contextoCorte(helpers, {
        'ld-boletos-preventa': '$50.000',
        'ld-boletos-taquilla': '$70.000',
        'ld-boletos-link': 'https://tickets.example.co/x',
        'ld-boletos-prev-fecha': '2026-11-30',
        'ld-boletos-prev-hora': '18:30'
    });

    var casos = [];
    function check(nombre, fn) {
        var ok = false;
        var detalle = '';
        try {
            var r = fn();
            ok = (r === true);
            if (!ok) detalle = 'devolvio ' + JSON.stringify(r);
        } catch (e) {
            detalle = 'excepcion: ' + (e && e.message);
        }
        casos.push({ nombre: nombre, ok: ok, detalle: detalle });
    }

    var ESPERADO_ISO = '2026-11-30T18:30:00-05:00';
    var MS_CORTE = Date.parse(ESPERADO_ISO);

    // 1-3 Normalizacion del formulario.
    check('1 fecha+hora -> ISO -05:00', function () {
        return ctx._prevNormalizarCorte('2026-11-30', '18:30') === ESPERADO_ISO;
    });
    check('2 fecha sin hora -> 23:59', function () {
        return ctx._prevNormalizarCorte('2026-11-30', '') === '2026-11-30T23:59:00-05:00';
    });
    check('3 hora invalida o fecha vacia -> null', function () {
        return ctx._prevNormalizarCorte('2026-11-30', '25:99') === null &&
               ctx._prevNormalizarCorte('', '18:30') === null;
    });

    // 4-6 Lectura de config_landing.
    check('4 content ISO -> ms', function () {
        return ctx._prevCorteDesdeContenido({
            content: { boletos: { preventa_hasta: ESPERADO_ISO } }
        }) === MS_CORTE;
    });
    check('5 config_landing string JSON anidado -> ms', function () {
        var cfg = JSON.stringify({
            content: { boletos: { preventa_hasta: ESPERADO_ISO } }
        });
        return ctx._prevCorteDesdeContenido(cfg) === MS_CORTE;
    });
    check('6 contenido ausente o corrupto -> null', function () {
        return ctx._prevCorteDesdeContenido(null) === null &&
               ctx._prevCorteDesdeContenido('{') === null &&
               ctx._prevCorteDesdeContenido({ content: { boletos: { preventa_hasta: 'no-es-fecha' } } }) === null;
    });

    // 7-10 Resolucion del corte por evento.
    check('7 corto desde contenido gana', function () {
        var ms = ctx._prevCorteEventoMs({
            config_landing: { content: { boletos: { preventa_hasta: ESPERADO_ISO } } },
            evento_inicio: '2026-12-01T02:00:00Z',
            fecha: '2026-12-05',
            hora: '21:00'
        });
        return ms === MS_CORTE;
    });
    check('8 fallback evento_inicio', function () {
        var ms = ctx._prevCorteEventoMs({ evento_inicio: '2026-12-01T02:00:00Z' });
        return ms === Date.parse('2026-12-01T02:00:00Z');
    });
    check('9 fallback fecha+hora Bogota', function () {
        var ms = ctx._prevCorteEventoMs({ fecha: '2026-12-05', hora: '21:00' });
        return ms === Date.parse('2026-12-05T21:00:00-05:00');
    });
    check('10 legado DD/MM/YYYY y sin hora', function () {
        var ms = ctx._prevCorteEventoMs({ fecha: '05/12/2026', hora: '21:00' });
        return ms === Date.parse('2026-12-05T21:00:00-05:00') &&
               ctx._prevCorteEventoMs({ fecha: '2026-12-05' }) === null;
    });

    // 11-14 Decision de compra preventa.
    check('11 created_at anterior al corte -> preventa', function () {
        return ctx._prevEsCompraPreventa({
            tipo: 'pago', created_at: '2026-11-29T12:00:00Z'
        }, MS_CORTE) === true;
    });
    check('12 created_at igual al corte -> NO preventa (estricto)', function () {
        return ctx._prevEsCompraPreventa({
            tipo: 'pago', created_at: ESPERADO_ISO
        }, MS_CORTE) === false;
    });
    check('13 tipo distinto de pago -> NO preventa', function () {
        return ctx._prevEsCompraPreventa({
            tipo: 'invitado', created_at: '2026-11-01T12:00:00Z'
        }, MS_CORTE) === false;
    });
    check('14 sin corte o created_at invalido -> false', function () {
        return ctx._prevEsCompraPreventa({ tipo: 'pago', created_at: '2026-11-01T12:00:00Z' }, null) === false &&
               ctx._prevEsCompraPreventa({ tipo: 'pago', created_at: 'basura' }, MS_CORTE) === false;
    });

    // 15-16 Construccion del objeto boletos (BUG-016).
    check('15 boletos con corte conserva preventa_hasta', function () {
        var b = ctx._prevBuildBoletos();
        return b && b.preventa === '$50.000' &&
               b.preventa_hasta === ESPERADO_ISO &&
               b.link === 'https://tickets.example.co/x';
    });
    check('16 formulario vacio -> null (no inventa bloque)', function () {
        var vacio = contextoCorte(helpers, {});
        return vacio._prevBuildBoletos() === null;
    });

    // 17-18 Agregacion del Panel.
    check('17 panel: 2 preventa + 1 taquilla', function () {
        var cortes = { ev1: MS_CORTE };
        var lista = [
            { tipo: 'pago', evento_id: 'ev1', created_at: '2026-11-01T12:00:00Z' },
            { tipo: 'pago', evento_id: 'ev1', created_at: '2026-11-20T12:00:00Z' },
            { tipo: 'pago', evento_id: 'ev1', created_at: '2026-12-01T12:00:00Z' }
        ];
        var prev = 0, taq = 0;
        lista.forEach(function (i) {
            if (i.tipo === 'pago' && typeof cortes[i.evento_id] === 'number') {
                if (ctx._prevEsCompraPreventa(i, cortes[i.evento_id])) prev++;
                else taq++;
            }
        });
        return prev === 2 && taq === 1;
    });
    check('18 panel: evento sin corte conserva clave pago', function () {
        var cortes = { ev2: ctx._prevCorteEventoMs({ nombre: 'sin fecha' }) };
        var claves = [];
        [{ tipo: 'pago', evento_id: 'ev2' }].forEach(function (i) {
            var k = i.tipo;
            if (i.tipo === 'pago' && typeof cortes[i.evento_id] === 'number') k = 'pago_prev';
            claves.push(k);
        });
        return claves[0] === 'pago' && cortes.ev2 === null;
    });

    // Reporte
    var pass = 0;
    console.log('smoke_preventa_corte.js - contrato content.boletos.preventa_hasta\n');
    casos.forEach(function (c) {
        if (c.ok) pass++;
        console.log((c.ok ? 'PASS' : 'FAIL') + ' ' + c.nombre + (c.ok ? '' : '  [' + c.detalle + ']'));
    });
    console.log('\nRESULTADO: ' + pass + '/' + casos.length + (pass === casos.length ? ' OK' : ' FALLA'));
    if (pass !== casos.length) process.exitCode = 1;
}

try {
    run();
} catch (e) {
    console.error('ERROR FATAL smoke_preventa_corte: ' + (e && e.message));
    process.exitCode = 1;
}
