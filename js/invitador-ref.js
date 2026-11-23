'use strict';
/* =====================================================================
   INVITADOR REF -- resolucion y persistencia del codigo de invitador.
   Vanilla puro (ADR-001): sin dependencias, sin build, sin DOM (solo
   sessionStorage con try/catch). Compatible con js/promo-cutoff.js:
   ambos cuelgan de window.HT.

   Contrato:
     HT.resolverInvitadorRef(client, ref) -> Promise<{codigo, nombre}>
     HT.refSesionGuardar(slug, ref) -> boolean
     HT.refSesionLeer(slug) -> string ('' si no hay ref valido)
     HT.refSesionBorrar(slug) -> boolean

   Motivo (ADR-062): `invitadores.codigo` dejo de ser unico. Hay una fila
   base (link_generado: '') y una fila por link con el MISMO codigo, con
   UNIQUE compuesto (codigo, link_generado). Con 2+ filas `maybeSingle()`
   responde 406 y data:null, y la atribucion se perdia en silencio.

   Reglas:
   - `.limit(1)` en lugar de `maybeSingle()`: deterministico, nunca 406.
   - Si el lookup falla (error, excepcion, 0 filas) se conserva el codigo
     crudo: la atribucion NUNCA se pierde, solo el nombre.
   - Reintento unico en mayusculas si el ref llego en minusculas.
   - Fail-open: estas funciones jamas lanzan y jamas bloquean un registro.
   ===================================================================== */
(function () {
    var HT = window.HT = window.HT || {};

    var PREFIJO = 'ht_ref_';

    // Normaliza a string recortado; cualquier otra cosa es ''.
    function __ref(ref) {
        if (typeof ref !== 'string') return '';
        return ref.trim();
    }

    // sessionStorage puede no existir o lanzar en modo privado.
    function __store() {
        try {
            if (typeof sessionStorage === 'undefined' || !sessionStorage) return null;
            return sessionStorage;
        } catch (e) {
            return null;
        }
    }

    // Aviso sin PII: solo el codigo de error del backend.
    function __aviso(error) {
        try {
            var cod = (error && (error.code || error.status)) || 'sin codigo';
            console.warn('[invitador-ref] lookup fallo (' + cod + ')');
        } catch (e) { /* silencio total: nunca romper por un log */ }
    }

    function __sinNombre(codigo) {
        return { codigo: codigo, nombre: null };
    }

    // Una pasada de lookup. Nunca rechaza: siempre resuelve un objeto
    // {fila} | {filas:0} | {fallo, error}.
    function __intento(client, valor) {
        return new Promise(function (resolve) {
            var q;
            try {
                q = client.from('invitadores')
                    .select('codigo,nombre')
                    .eq('codigo', valor)
                    .limit(1);
            } catch (e) {
                resolve({ fallo: true, error: e });
                return;
            }
            Promise.resolve(q).then(function (res) {
                var data = res && res.data;
                var error = res && res.error;
                if (error) { resolve({ fallo: true, error: error }); return; }
                if (Array.isArray(data)) {
                    if (!data.length) { resolve({ filas: 0 }); return; }
                    resolve({ fila: data[0] || null });
                    return;
                }
                if (data && typeof data === 'object') { resolve({ fila: data }); return; }
                resolve({ filas: 0 });
            }, function (e) {
                resolve({ fallo: true, error: e });
            });
        });
    }

    function __desdeFila(fila, alt) {
        var codigo = (fila && typeof fila.codigo === 'string' && fila.codigo) ? fila.codigo : alt;
        var nombre = (fila && typeof fila.nombre === 'string' && fila.nombre) ? fila.nombre : null;
        return { codigo: codigo, nombre: nombre };
    }

    HT.resolverInvitadorRef = function (client, ref) {
        var codigo = __ref(ref);
        if (!codigo) return Promise.resolve({ codigo: null, nombre: null });
        if (!client || typeof client.from !== 'function') return Promise.resolve(__sinNombre(codigo));

        return __intento(client, codigo).then(function (r1) {
            if (r1.fila) return __desdeFila(r1.fila, codigo);
            if (r1.fallo) { __aviso(r1.error); return __sinNombre(codigo); }

            // 0 filas: reintento unico en mayusculas (los codigos se crean
            // en mayusculas, admin.html:9222).
            var alt = codigo.toUpperCase();
            if (alt === codigo) return __sinNombre(codigo);

            return __intento(client, alt).then(function (r2) {
                if (r2.fila) return __desdeFila(r2.fila, alt);
                if (r2.fallo) { __aviso(r2.error); return __sinNombre(codigo); }
                // 0 filas tambien con mayusculas (RLS o codigo inexistente):
                // el codigo crudo se conserva, solo falta el nombre.
                return __sinNombre(codigo);
            });
        }).catch(function (e) {
            __aviso(e);
            return __sinNombre(codigo);
        });
    };

    HT.refSesionGuardar = function (slug, ref) {
        var clave = __ref(slug);
        var valor = __ref(ref);
        if (!clave || !valor) return false;
        var st = __store();
        if (!st) return false;
        try {
            st.setItem(PREFIJO + clave, JSON.stringify({ slug: clave, ref: valor }));
            return true;
        } catch (e) {
            return false;
        }
    };

    // Borra el ref de la sesion tras un registro exitoso: evita atribuir un
    // segundo registro del mismo dispositivo al invitador del primero.
    HT.refSesionBorrar = function (slug) {
        var clave = __ref(slug);
        if (!clave) return false;
        var st = __store();
        if (!st) return false;
        try {
            st.removeItem(PREFIJO + clave);
            return true;
        } catch (e) {
            return false;
        }
    };

    HT.refSesionLeer = function (slug) {
        var clave = __ref(slug);
        if (!clave) return '';
        var st = __store();
        if (!st) return '';
        try {
            var raw = st.getItem(PREFIJO + clave);
            if (!raw) return '';
            var obj = JSON.parse(raw);
            if (!obj || typeof obj !== 'object') return '';
            // Solo se acepta el ref guardado para ESTE slug.
            if (obj.slug !== clave) return '';
            return __ref(obj.ref);
        } catch (e) {
            return '';
        }
    };
})();
