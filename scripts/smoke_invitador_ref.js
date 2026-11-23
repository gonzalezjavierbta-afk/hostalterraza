'use strict';
/* =====================================================================
   SMOKE PERMANENTE -- js/invitador-ref.js
   Bug real (ANCESTRAL): con 2+ filas en `invitadores` para el mismo
   codigo (ADR-062), `maybeSingle()` devolvia 406 y la atribucion
   (ref_codigo/ref_nombre) quedaba NULL en silencio.

   Cubre 8 asserts:
     1. (a) 3 filas mismo codigo -> devuelve la PRIMERA y su nombre, con limit(1).
     2. (b) error 406 -> {codigo: ref crudo, nombre: null}.
     3. (b) warn sin PII con el codigo de error.
     4. (c) 0 filas y ref en minusculas -> reintento unico en mayusculas.
     5. (d) ref vacio -> {codigo: null, nombre: null} y CERO consultas.
     6. (e) sessionStorage: guarda y lee por slug.
     7. (e) sessionStorage: rechaza un slug distinto.
     8. (f) lookup que lanza excepcion -> conserva el codigo.

   Vanilla + vm, sin dependencias. Uso: node scripts/smoke_invitador_ref.js
   ===================================================================== */
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const RUTA = path.join(__dirname, '..', 'js', 'invitador-ref.js');

let ok = 0;
let total = 0;
const fallos = [];

function check(nombre, cond, detalle) {
    total++;
    if (cond) {
        ok++;
        console.log('  OK  ' + nombre);
    } else {
        fallos.push(nombre + (detalle ? ' :: ' + detalle : ''));
        console.log('  FAIL ' + nombre + (detalle ? ' :: ' + detalle : ''));
    }
}

// Contexto vm con window/console/sessionStorage falsos.
function crearContexto() {
    const warns = [];
    const store = {};
    const sessionStorage = {
        getItem(k) { return Object.prototype.hasOwnProperty.call(store, k) ? store[k] : null; },
        setItem(k, v) { store[k] = String(v); },
        removeItem(k) { delete store[k]; }
    };
    const vmCtx = {
        console: { warn(m) { warns.push(String(m)); }, log() {}, error() {} },
        sessionStorage,
        JSON,
        Promise,
        String,
        Object,
        Array
    };
    vmCtx.window = vmCtx;
    vm.createContext(vmCtx);
    vm.runInContext(fs.readFileSync(RUTA, 'utf8'), vmCtx, { filename: 'js/invitador-ref.js' });
    return { HT: vmCtx.window.HT, warns, store };
}

// Cliente stub estilo supabase-js: from().select().eq().limit() -> Promise<{data,error}>
// `responder(valorEq, estado, n)` decide la respuesta de cada lookup.
function crearCliente(responder, opciones) {
    const opts = opciones || {};
    const estado = { eq: [], limites: [], peticiones: 0, tablas: [], selects: [] };
    const client = {
        from(tabla) {
            estado.peticiones++;
            estado.tablas.push(tabla);
            if (opts.lanza) throw new Error('boom de red');
            let ultimo = null;
            const q = {
                select(cols) { estado.selects.push(cols); return q; },
                eq(col, val) { ultimo = val; estado.eq.push(val); return q; },
                limit(n) {
                    estado.limites.push(n);
                    return Promise.resolve(responder(ultimo, estado, n));
                }
            };
            return q;
        }
    };
    return { client, estado };
}

const FILAS = [
    { codigo: 'ABC123', nombre: 'Ana' },
    { codigo: 'ABC123', nombre: 'Beto' },
    { codigo: 'ABC123', nombre: 'Carla' }
];

(async function main() {
    const ctx = crearContexto();
    console.log('[smoke_invitador_ref] ' + RUTA);

    // (a) 3 filas con el MISMO codigo: limit(1) devuelve la primera.
    const a = crearCliente(() => ({ data: FILAS, error: null }));
    const rA = await ctx.HT.resolverInvitadorRef(a.client, 'ABC123');
    check('(a) 3 filas mismo codigo -> primera fila + limit(1)',
        rA.codigo === 'ABC123' && rA.nombre === 'Ana' &&
        a.estado.limites.length === 1 && a.estado.limites[0] === 1 && a.estado.peticiones === 1,
        JSON.stringify(rA) + ' | limites=' + JSON.stringify(a.estado.limites));

    // (b) error 406: se conserva el codigo crudo, sin nombre.
    const b = crearCliente(() => ({ data: null, error: { code: '406', message: 'JSON object requested' } }));
    const rB = await ctx.HT.resolverInvitadorRef(b.client, 'XYZ789');
    check('(b) error 406 -> {codigo: ref, nombre: null}',
        rB.codigo === 'XYZ789' && rB.nombre === null && b.estado.peticiones === 1,
        JSON.stringify(rB) + ' | peticiones=' + b.estado.peticiones);

    // (b) aviso sin PII: solo el codigo de error.
    const warnEsperado = '[invitador-ref] lookup fallo (406)';
    check('(b) warn sin PII con el codigo de error',
        ctx.warns.length === 1 && ctx.warns[0] === warnEsperado && ctx.warns[0].indexOf('XYZ789') === -1,
        JSON.stringify(ctx.warns));

    // (c) 0 filas con ref en minusculas -> reintento unico en mayusculas.
    const c = crearCliente((valor) => {
        if (valor === 'ABC123') return { data: [{ codigo: 'ABC123', nombre: 'Ana' }], error: null };
        return { data: [], error: null };
    });
    const rC = await ctx.HT.resolverInvitadorRef(c.client, 'abc123');
    check('(c) minusculas -> reintento en mayusculas',
        rC.codigo === 'ABC123' && rC.nombre === 'Ana' &&
        c.estado.peticiones === 2 &&
        c.estado.eq.length === 2 && c.estado.eq[0] === 'abc123' && c.estado.eq[1] === 'ABC123',
        JSON.stringify(rC) + ' | eq=' + JSON.stringify(c.estado.eq));

    // (d) ref vacio o no-string: nada de red.
    const d = crearCliente(() => ({ data: FILAS, error: null }));
    const rD1 = await ctx.HT.resolverInvitadorRef(d.client, '');
    const rD2 = await ctx.HT.resolverInvitadorRef(d.client, '   ');
    const rD3 = await ctx.HT.resolverInvitadorRef(d.client, null);
    const rD4 = await ctx.HT.resolverInvitadorRef(d.client, 42);
    check('(d) ref vacio/no-string -> {null,null} sin consultar',
        rD1.codigo === null && rD1.nombre === null &&
        rD2.codigo === null && rD2.nombre === null &&
        rD3.codigo === null && rD3.nombre === null &&
        rD4.codigo === null && rD4.nombre === null &&
        d.estado.peticiones === 0,
        JSON.stringify([rD1, rD2, rD3, rD4]) + ' | peticiones=' + d.estado.peticiones);

    // (e) sessionStorage: guarda y lee por slug.
    const guardado = ctx.HT.refSesionGuardar('ancestral', 'ABC123');
    const leido = ctx.HT.refSesionLeer('ancestral');
    const clave = Object.keys(ctx.store);
    check('(e) guarda/lee por slug (clave ht_ref_<slug>)',
        guardado === true && leido === 'ABC123' &&
        clave.length === 1 && clave[0] === 'ht_ref_ancestral' &&
        JSON.parse(ctx.store['ht_ref_ancestral']).slug === 'ancestral',
        guardado + ' | ' + leido + ' | ' + JSON.stringify(clave));

    // (e) slug distinto: no filtra el ref de otro evento.
    check('(e) rechaza slug distinto y slug invalido',
        ctx.HT.refSesionLeer('otro-evento') === '' &&
        ctx.HT.refSesionLeer('') === '' &&
        ctx.HT.refSesionGuardar('', 'ABC123') === false,
        JSON.stringify(ctx.HT.refSesionLeer('otro-evento')));

    // (f) lookup que lanza excepcion -> conserva el codigo y avisa.
    const f = crearCliente(() => ({ data: FILAS, error: null }), { lanza: true });
    const rF = await ctx.HT.resolverInvitadorRef(f.client, 'LPQ456');
    check('(f) excepcion -> conserva el codigo',
        rF.codigo === 'LPQ456' && rF.nombre === null &&
        ctx.warns.length === 2 && ctx.warns[1].indexOf('LPQ456') === -1,
        JSON.stringify(rF) + ' | warns=' + JSON.stringify(ctx.warns));

    // (g) borrar el ref tras un registro exitoso (evita que un segundo
    // registro del mismo dispositivo herede la atribucion del primero).
    ctx.HT.refSesionGuardar('ancestral', 'XYZ999');
    const borrado = ctx.HT.refSesionBorrar('ancestral');
    check('(g) borra el ref por slug',
        borrado === true &&
        ctx.HT.refSesionLeer('ancestral') === '' &&
        !Object.prototype.hasOwnProperty.call(ctx.store, 'ht_ref_ancestral') &&
        ctx.HT.refSesionBorrar('') === false,
        borrado + ' | leido=' + JSON.stringify(ctx.HT.refSesionLeer('ancestral')));

    console.log('');
    console.log('RESULTADO ' + ok + '/' + total);
    if (fallos.length) {
        console.log('FALLOS:');
        fallos.forEach((f2) => console.log('  - ' + f2));
        process.exitCode = 1;
    }
})();
