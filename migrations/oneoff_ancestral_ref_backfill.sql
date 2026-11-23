-- =====================================================================
-- oneoff_ancestral_ref_backfill.sql
-- Sistema QR Hostal Terraza / ExploraCO
-- Fecha: 2026-11-23
-- Estado: ESCRITO, NO EJECUTADO
-- =====================================================================
--
-- PROPOSITO
--   Reparar DOS filas de `public.inscritos` del evento ANCESTRAL que
--   quedaron con `ref_codigo` y `ref_nombre` en NULL pese a haberse
--   registrado desde el link de un invitador (fallo de atribucion: el
--   front no persistio la referencia en el INSERT). El fix de codigo
--   (en curso, otro agente) evita que vuelva a pasar; este one-off
--   repara unicamente esas dos filas historicas.
--
-- ALCANCE
--   Solo UPDATE de `ref_codigo` y `ref_nombre` en `public.inscritos`.
--   No hay DELETE, TRUNCATE ni DDL, asi que NO se incluye el NOTIFY de
--   recarga de PostgREST (no aplica sin cambios de esquema).
--   Maximo 2 filas por corrida: los guards de la FASE 2 abortan con 0 o
--   con mas de 2 candidatas, para no tocar filas ajenas.
--
-- PRERREQUISITO HUMANO (obligatorio ANTES de la FASE 2)
--   1. Confirmar el codigo REAL del invitador por el que entraron las dos
--      asistentes (Maria Clara y Maria Jose). No se puede deducir desde
--      la base: la fila quedo sin referencia. Si el codigo es otro, el
--      UPDATE seria consistente pero la atribucion quedaria mal.
--   2. Confirmar el slug o el nombre del evento ANCESTRAL: el patron debe
--      resolver EXACTAMENTE 1 fila en `public.eventos` (si resuelve 0 o
--      mas de 1, el script aborta).
--   3. Opcional: los nombres exactos de las dos asistentes. Si no se
--      llenan, el filtro es `nombre ILIKE 'maria%'`.
--
-- PLACEHOLDERS (reemplazar ANTES de ejecutar; sin comillas adicionales)
--   {{INVITADOR_CODIGO}}      obligatorio  codigo del invitador
--   {{EVENTO_SLUG_O_NOMBRE}}  obligatorio  fragmento de eventos.slug o eventos.nombre
--   {{NOMBRE_1}}              opcional     nombre exacto de la asistente 1 (o '')
--   {{NOMBRE_2}}              opcional     nombre exacto de la asistente 2 (o '')
--   {{CONFIRMA_FASE_2}}       obligatorio  la cadena SI en la FASE 2; es el
--                                         gate humano (en el RUN 1 se deja
--                                         intacta: la FASE 1 no la usa y la
--                                         FASE 2 aborta si no dice SI)
--   Si queda CUALQUIER llave doble sin reemplazar, el script ABORTA con
--   RAISE EXCEPTION (fail-closed). Las opcionales que no se usen se dejan
--   como cadena vacia: ''
--
-- EJECUCION EN DOS RUNS SEPARADOS (obligatorio)
--   RUN 1 -> FASE 1 (solo lectura): resuelve evento e invitador, lista las
--            candidatas por NOTICE y en un grid. No escribe nada.
--   RUN 2 -> FASE 2 (escritura): exige {{CONFIRMA_FASE_2}} = SI, repite la
--            resolucion con los mismos guards, cuenta las candidatas,
--            actualiza y lista lo afectado.
--   Nunca ejecutar la FASE 2 sin haber leido el resultado de la FASE 1.
--
-- ROLLBACK (documentado al final del archivo, comentado)
--   Volver a NULL `ref_codigo` y `ref_nombre` SOLO en los ids capturados
--   en la salida de la FASE 2. Cero Borrado: no se elimina ninguna fila.
--
-- IDEMPOTENCIA
--   Re-ejecutar la FASE 2 no vuelve a tocar las filas ya reparadas: el
--   filtro exige `ref_codigo IS NULL`, asi que una segunda corrida
--   encuentra 0 candidatas y ABORTA ("nada que reparar") sin escribir.
--
-- NOTAS
--   - Ejecutar en el SQL Editor de Supabase (rol owner/service: el RLS no
--     limita el UPDATE del owner).
--   - ADR-062: `invitadores.codigo` YA NO es UNIQUE (el UNIQUE es
--     compuesto: codigo + link_generado), por lo que un codigo puede
--     tener varias filas. Este script exige que todas coincidan en
--     `nombre`, aborta si discrepan y toma el nombre canonico con
--     max(nombre).
--   - Filas con `ref_codigo = ''` (cadena vacia) NO son el caso de este
--     script: aqui solo se repara NULL.
--   - Documentar la ejecucion y el resultado en "Sistema QR desarrollo/TASKS.md".
-- =====================================================================


-- =====================================================================
-- FASE 1: PREVISION (SOLO LECTURA, NO ESCRIBE)
-- =====================================================================

DO $anc_pre$
DECLARE
    -- chr(123) = '{'. Se arma la llave doble sin literal para que el
    -- conteo de placeholders del archivo quede limpio.
    v_llave   text := chr(123) || chr(123);
    v_cod     text := '{{INVITADOR_CODIGO}}';
    v_evp     text := '{{EVENTO_SLUG_O_NOMBRE}}';
    v_n1      text := '{{NOMBRE_1}}';
    v_n2      text := '{{NOMBRE_2}}';
    v_nombres text[] := ARRAY[]::text[];
    v_hay_nom boolean := false;
    v_nev     int;
    v_ev_id   uuid;
    v_ev_slug text;
    v_ev_nom  text;
    v_ninv    int;
    v_ndist   int;
    v_inv_nom text;
    v_cnt     int := 0;
    v_otros   int := 0;
    r         record;
BEGIN
    -- 1. Guard de placeholders -------------------------------------------------
    IF position(v_llave in v_cod) > 0
       OR position(v_llave in v_evp) > 0
       OR position(v_llave in v_n1) > 0
       OR position(v_llave in v_n2) > 0 THEN
        RAISE EXCEPTION 'ABORTADO: quedan llaves dobles sin reemplazar en el archivo. Reemplace INVITADOR_CODIGO y EVENTO_SLUG_O_NOMBRE; las opcionales NOMBRE_1 y NOMBRE_2 no usadas deben quedar como cadena vacia.';
    END IF;

    v_cod := btrim(v_cod);
    v_evp := btrim(v_evp);
    v_n1  := btrim(v_n1);
    v_n2  := btrim(v_n2);

    IF v_cod = '' THEN
        RAISE EXCEPTION 'ABORTADO: INVITADOR_CODIGO quedo vacio.';
    END IF;
    IF v_evp = '' THEN
        RAISE EXCEPTION 'ABORTADO: EVENTO_SLUG_O_NOMBRE quedo vacio.';
    END IF;

    IF v_n1 <> '' THEN
        v_nombres := v_nombres || v_n1;
    END IF;
    IF v_n2 <> '' THEN
        v_nombres := v_nombres || v_n2;
    END IF;
    v_hay_nom := (cardinality(v_nombres) > 0);

    -- 2. Resolucion del EVENTO (exactamente 1) --------------------------------
    SELECT count(*) INTO v_nev
      FROM public.eventos e
     WHERE e.slug ILIKE ('%' || v_evp || '%')
        OR e.nombre ILIKE ('%' || v_evp || '%');

    IF v_nev = 0 THEN
        RAISE EXCEPTION 'ABORTADO: EVENTO_SLUG_O_NOMBRE (%) no matchea ningun evento.', v_evp;
    END IF;
    IF v_nev > 1 THEN
        RAISE EXCEPTION 'ABORTADO: EVENTO_SLUG_O_NOMBRE (%) matchea % eventos. Use un fragmento mas especifico (slug completo recomendado).', v_evp, v_nev;
    END IF;

    SELECT e.id, e.slug, e.nombre
      INTO v_ev_id, v_ev_slug, v_ev_nom
      FROM public.eventos e
     WHERE e.slug ILIKE ('%' || v_evp || '%')
        OR e.nombre ILIKE ('%' || v_evp || '%')
     LIMIT 1;

    -- 3. Resolucion del INVITADOR (sin ambiguedad, ADR-062) -------------------
    SELECT count(*), count(DISTINCT coalesce(i.nombre, ''))
      INTO v_ninv, v_ndist
      FROM public.invitadores i
     WHERE i.codigo = v_cod;

    IF v_ninv = 0 THEN
        RAISE EXCEPTION 'ABORTADO: el codigo de invitador % no existe en public.invitadores.', v_cod;
    END IF;
    IF v_ndist > 1 THEN
        RAISE EXCEPTION 'ABORTADO: el codigo % resuelve % filas con nombres distintos. Resolver a mano antes de ejecutar.', v_cod, v_ninv;
    END IF;

    SELECT max(i.nombre) INTO v_inv_nom
      FROM public.invitadores i
     WHERE i.codigo = v_cod;

    IF v_inv_nom IS NULL OR btrim(v_inv_nom) = '' THEN
        RAISE EXCEPTION 'ABORTADO: el codigo % no tiene nombre de invitador usable (NULL o vacio).', v_cod;
    END IF;

    RAISE NOTICE 'Evento resuelto: % (slug %), id %', v_ev_nom, v_ev_slug, v_ev_id;
    RAISE NOTICE 'Invitador resuelto: codigo %, nombre canonico %, filas con ese codigo %', v_cod, v_inv_nom, v_ninv;

    -- 4. Previsualizacion por NOTICE (una linea por candidata) ----------------
    FOR r IN
        SELECT i.id, i.nombre, i.cedula, i.tipo, i.created_at, i.ref_codigo, i.ref_nombre
          FROM public.inscritos i
         WHERE i.evento_id = v_ev_id
           AND i.ref_codigo IS NULL
           AND (coalesce(i.nombre, '') ILIKE 'maria%'
                OR (v_hay_nom AND i.nombre = ANY (v_nombres)))
           AND (NOT v_hay_nom OR i.nombre = ANY (v_nombres))
         ORDER BY i.created_at NULLS LAST, i.nombre
    LOOP
        v_cnt := v_cnt + 1;
        IF coalesce(r.tipo, '') <> 'pago' THEN
            v_otros := v_otros + 1;
        END IF;
        RAISE NOTICE 'candidata: id=% nombre=% cedula=% tipo=% created_at=% ref_codigo=% ref_nombre=%',
              r.id, r.nombre, r.cedula, r.tipo, r.created_at, r.ref_codigo, r.ref_nombre;
    END LOOP;

    RAISE NOTICE 'Candidatas a reparar: % (esperado 2; la FASE 2 aborta si es 0 o si supera 2)', v_cnt;

    IF v_cnt = 0 THEN
        RAISE WARNING 'Sin candidatas: revise el evento, el patron de nombre o si las filas ya fueron reparadas.';
    END IF;

    IF v_otros > 0 THEN
        RAISE WARNING 'Atencion: % candidata(s) no son tipo=pago. Revisar el grid antes de la FASE 2.', v_otros;
    END IF;

    RAISE NOTICE 'FASE 1 completada: no se escribio nada.';
END
$anc_pre$;


-- Grid de candidatas (mismos filtros que el UPDATE; solo lectura).
-- Revisar aca nombre, cedula, tipo, created_at antes de pasar a la FASE 2.
WITH p AS (
    SELECT '{{EVENTO_SLUG_O_NOMBRE}}'::text        AS ev_pat,
           nullif(btrim('{{NOMBRE_1}}'), '')::text AS n1,
           nullif(btrim('{{NOMBRE_2}}'), '')::text AS n2
), f AS (
    SELECT p.ev_pat,
           array_remove(ARRAY[p.n1, p.n2]::text[], NULL::text) AS nombres
      FROM p
)
SELECT i.id,
       i.nombre,
       i.cedula,
       i.tipo,
       i.created_at,
       i.ref_codigo,
       i.ref_nombre
  FROM public.inscritos i
  CROSS JOIN f
 WHERE i.evento_id = (
           SELECT e.id
             FROM public.eventos e
            WHERE e.slug ILIKE ('%' || f.ev_pat || '%')
               OR e.nombre ILIKE ('%' || f.ev_pat || '%')
       )
   AND i.ref_codigo IS NULL
   AND (coalesce(i.nombre, '') ILIKE 'maria%'
        OR (cardinality(f.nombres) > 0 AND i.nombre = ANY (f.nombres)))
   AND (cardinality(f.nombres) = 0 OR i.nombre = ANY (f.nombres))
 ORDER BY i.created_at NULLS LAST, i.nombre;


-- =====================================================================
-- FASE 2: REPARACION (UNICA ESCRITURA DEL ARCHIVO)
-- Ejecutar SOLO despues de revisar la FASE 1 y con {{CONFIRMA_FASE_2}} = SI
-- =====================================================================

BEGIN;

-- Limpieza defensiva SOLO del objeto temporal (pg_temp): no puede tocar
-- ninguna tabla persistente aunque exista un nombre parecido en public.
DROP TABLE IF EXISTS pg_temp._anc_ref_afectadas;

CREATE TEMP TABLE _anc_ref_afectadas ON COMMIT DROP AS
    SELECT i.id, i.nombre, i.ref_codigo, i.ref_nombre
      FROM public.inscritos i
     WITH NO DATA;

DO $anc_upd$
DECLARE
    v_llave   text := chr(123) || chr(123);
    v_conf    text := '{{CONFIRMA_FASE_2}}';
    v_cod     text := '{{INVITADOR_CODIGO}}';
    v_evp     text := '{{EVENTO_SLUG_O_NOMBRE}}';
    v_n1      text := '{{NOMBRE_1}}';
    v_n2      text := '{{NOMBRE_2}}';
    v_nombres text[] := ARRAY[]::text[];
    v_hay_nom boolean := false;
    v_nev     int;
    v_ev_id   uuid;
    v_ev_slug text;
    v_ev_nom  text;
    v_ninv    int;
    v_ndist   int;
    v_inv_nom text;
    v_cnt     int;
    v_afect   int;
BEGIN
    -- 1. Guards de placeholders y gate humano ----------------------------------
    IF position(v_llave in v_conf) > 0
       OR position(v_llave in v_cod) > 0
       OR position(v_llave in v_evp) > 0
       OR position(v_llave in v_n1) > 0
       OR position(v_llave in v_n2) > 0 THEN
        RAISE EXCEPTION 'ABORTADO: quedan llaves dobles sin reemplazar en el archivo. Reemplace todos los placeholders documentados (las opcionales no usadas quedan como cadena vacia).';
    END IF;

    IF btrim(v_conf) <> 'SI' THEN
        RAISE EXCEPTION 'ABORTADO (gate humano): CONFIRMA_FASE_2 debe ser exactamente SI para ejecutar la reparacion.';
    END IF;

    v_cod := btrim(v_cod);
    v_evp := btrim(v_evp);
    v_n1  := btrim(v_n1);
    v_n2  := btrim(v_n2);

    IF v_cod = '' THEN
        RAISE EXCEPTION 'ABORTADO: INVITADOR_CODIGO quedo vacio.';
    END IF;
    IF v_evp = '' THEN
        RAISE EXCEPTION 'ABORTADO: EVENTO_SLUG_O_NOMBRE quedo vacio.';
    END IF;

    IF v_n1 <> '' THEN
        v_nombres := v_nombres || v_n1;
    END IF;
    IF v_n2 <> '' THEN
        v_nombres := v_nombres || v_n2;
    END IF;
    v_hay_nom := (cardinality(v_nombres) > 0);

    -- 2. Evento: exactamente 1 -------------------------------------------------
    SELECT count(*) INTO v_nev
      FROM public.eventos e
     WHERE e.slug ILIKE ('%' || v_evp || '%')
        OR e.nombre ILIKE ('%' || v_evp || '%');

    IF v_nev = 0 THEN
        RAISE EXCEPTION 'ABORTADO: EVENTO_SLUG_O_NOMBRE (%) no matchea ningun evento.', v_evp;
    END IF;
    IF v_nev > 1 THEN
        RAISE EXCEPTION 'ABORTADO: EVENTO_SLUG_O_NOMBRE (%) matchea % eventos. Use el slug completo.', v_evp, v_nev;
    END IF;

    SELECT e.id, e.slug, e.nombre
      INTO v_ev_id, v_ev_slug, v_ev_nom
      FROM public.eventos e
     WHERE e.slug ILIKE ('%' || v_evp || '%')
        OR e.nombre ILIKE ('%' || v_evp || '%')
     LIMIT 1;

    -- 3. Invitador sin ambiguedad (ADR-062) ------------------------------------
    SELECT count(*), count(DISTINCT coalesce(i.nombre, ''))
      INTO v_ninv, v_ndist
      FROM public.invitadores i
     WHERE i.codigo = v_cod;

    IF v_ninv = 0 THEN
        RAISE EXCEPTION 'ABORTADO: el codigo de invitador % no existe en public.invitadores.', v_cod;
    END IF;
    IF v_ndist > 1 THEN
        RAISE EXCEPTION 'ABORTADO: el codigo % resuelve % filas con nombres distintos.', v_cod, v_ninv;
    END IF;

    SELECT max(i.nombre) INTO v_inv_nom
      FROM public.invitadores i
     WHERE i.codigo = v_cod;

    IF v_inv_nom IS NULL OR btrim(v_inv_nom) = '' THEN
        RAISE EXCEPTION 'ABORTADO: el codigo % no tiene nombre de invitador usable.', v_cod;
    END IF;

    RAISE NOTICE 'Evento: % (id %). Invitador: % -> %', v_ev_nom, v_ev_id, v_cod, v_inv_nom;

    -- 4. Conteo de candidatas ANTES de escribir --------------------------------
    SELECT count(*) INTO v_cnt
      FROM public.inscritos i
     WHERE i.evento_id = v_ev_id
       AND i.ref_codigo IS NULL
       AND (coalesce(i.nombre, '') ILIKE 'maria%'
            OR (v_hay_nom AND i.nombre = ANY (v_nombres)))
       AND (NOT v_hay_nom OR i.nombre = ANY (v_nombres));

    RAISE NOTICE 'Candidatas detectadas: %', v_cnt;

    IF v_cnt = 0 THEN
        RAISE EXCEPTION 'ABORTADO: no hay nada que reparar (0 filas con ref_codigo NULL para el filtro). No se escribio nada.';
    END IF;
    IF v_cnt > 2 THEN
        RAISE EXCEPTION 'ABORTADO: el filtro matchea % filas (maximo esperado 2). El patron es mas amplio de lo previsto; acote con NOMBRE_1/NOMBRE_2. No se escribio nada.', v_cnt;
    END IF;

    -- 5. UNICO UPDATE del archivo, acotado y con RETURNING en CTE --------------
    WITH upd AS (
        UPDATE public.inscritos AS i
           SET ref_codigo = v_cod,
               ref_nombre = v_inv_nom
         WHERE i.evento_id = v_ev_id
           AND i.ref_codigo IS NULL
           AND (coalesce(i.nombre, '') ILIKE 'maria%'
                OR (v_hay_nom AND i.nombre = ANY (v_nombres)))
           AND (NOT v_hay_nom OR i.nombre = ANY (v_nombres))
        RETURNING i.id, i.nombre, i.ref_codigo, i.ref_nombre
    )
    INSERT INTO _anc_ref_afectadas (id, nombre, ref_codigo, ref_nombre)
    SELECT id, nombre, ref_codigo, ref_nombre FROM upd;

    GET DIAGNOSTICS v_afect = ROW_COUNT;

    RAISE NOTICE 'Filas afectadas: %', v_afect;

    IF v_afect = 0 OR v_afect > 2 OR v_afect <> v_cnt THEN
        RAISE EXCEPTION 'ABORTADO: UPDATE inconsistente (candidatas %, afectadas %). Se revierte todo, no se toco ninguna fila.', v_cnt, v_afect;
    END IF;

    RAISE NOTICE 'OK: % fila(s) reparadas con ref_codigo=% ref_nombre=%', v_afect, v_cod, v_inv_nom;
END
$anc_upd$;

-- Filas efectivamente reparadas (capturar estos id para el rollback).
SELECT id, nombre, ref_codigo, ref_nombre
  FROM _anc_ref_afectadas
 ORDER BY nombre;

COMMIT;


-- =====================================================================
-- VERIFICACION POSTERIOR (comentada: NO se ejecuta con el script)
-- =====================================================================
--
-- a) Filas reparadas (esperado: 2 filas, ref_codigo y ref_nombre no NULL).
--    Reemplace los ids por los capturados en la salida de la FASE 2.
--
-- SELECT id, nombre, cedula, tipo, created_at, ref_codigo, ref_nombre
--   FROM public.inscritos
--  WHERE id IN ('<ID_1>', '<ID_2>')
--  ORDER BY nombre;
--
-- b) Pendientes de atribucion del evento (esperado: 0 pagos sin referencia,
--    o el numero que corresponda si hay otros casos fuera de este alcance).
--
-- SELECT count(*) AS pendientes_pago_sin_ref
--   FROM public.inscritos i
--  WHERE i.evento_id = (
--            SELECT e.id FROM public.eventos e
--             WHERE e.slug = '<SLUG_RESUELTO>'
--        )
--    AND i.ref_codigo IS NULL
--    AND i.tipo = 'pago';
--
-- c) Reparto por invitador del evento (esperado: el codigo reparado con +2).
--
-- SELECT coalesce(ref_codigo, '(sin ref)') AS ref_codigo,
--        coalesce(ref_nombre, '(sin nombre)') AS ref_nombre,
--        count(*) AS inscritos
--   FROM public.inscritos i
--  WHERE i.evento_id = (
--            SELECT e.id FROM public.eventos e
--             WHERE e.slug = '<SLUG_RESUELTO>'
--        )
--  GROUP BY 1, 2
--  ORDER BY inscritos DESC;
--
-- =====================================================================
-- ROLLBACK (comentado: solo si la reparacion se atribuyo mal)
-- Volver a NULL UNICAMENTE los ids tocados, y solo si siguen con los
-- valores que escribio este script (no pisa cambios posteriores).
-- Cero Borrado: no se elimina ninguna fila.
-- =====================================================================
--
-- BEGIN;
--
-- UPDATE public.inscritos
--    SET ref_codigo = NULL,
--        ref_nombre = NULL
--  WHERE id IN ('<ID_1>', '<ID_2>')
--    AND ref_codigo = '<CODIGO_CANONICO>'
--    AND ref_nombre = '<NOMBRE_CANONICO>';
--
-- -- Verificar ANTES del COMMIT: debe reportar exactamente 2.
-- -- Si reporta 0 o 1, hacer ROLLBACK y revisar a mano.
--
-- COMMIT;
--
-- =====================================================================
-- FIN
-- =====================================================================
