-- ============================================================================
-- ADR-078b | Hotfix del cron de recordatorios automaticos (H1 + H2b + H9)
-- Archivo   : migrations/adr078b_fix_cron_recordatorios.sql
-- Version   : v1.3
-- Fecha     : 2027-01-01
-- Autor     : @sql-security (ExploraCO)
-- Base      : migrations/adr078_cron_recordatorios.sql (version VIGENTE, sin
--             modificar). Esta migracion solo reemplaza el cuerpo de la funcion
--             public.fn_enviar_recordatorios_pendientes().
-- ============================================================================
-- HISTORIAL DE VERSIONES DE ESTE ARCHIVO
--   v1.3 (2027-01-01): hardening R3, sin tocar la firma.
--        Saneo de controles C0/C1, btrim y left() al p_max REAL de la RPC
--        para i.email (254), i.cedula (32), evento_nombre (200),
--        evento_fecha (80), evento_hora (20) y evento_lugar (200). Email
--        vacio o con forma invalida tras sanear: la fila cuenta en 'errores'
--        y se salta (CONTINUE), sin inventar direccion de relleno.
--   v1.2 (2027-01-01): hardening R1 + R2, sin tocar la firma.
--        (a) R1: el qr_code del inscrito y el slug se sanean de controles
--            C0/C1 y se truncan a 600 antes de la RPC. Un 'https://...' con un
--            control char hacia que fn_adr076_texto_limpio lanzara 22023 y esa
--            excepcion, no capturada, abortaba el loop completo.
--        (b) R2: el nombre se sanea de controles, se trunca a 120 (la Edge
--            responde 400 por encima de MAX_NOMBRE_LEN) y conserva el fallback
--            'Asistente' si queda vacio.
--        (c) Verificaciones: (6) reescrita como SQL ejecutable solo sobre
--            'b9-smoke-evt', (8) nueva de paridad y permisos, H9 actualizado.
--        Firma, RETURNS jsonb, SECURITY DEFINER, search_path, REVOKE/GRANT y
--        la frontera de idempotencia quedan INTACTOS.
--   v1.1 (2026-11-01): blindaje slug NULL. v1.0 ya aplicada en la base;
--        re-ejecutar este archivo para tomar v1.1.
--        Si eventos.slug es NULL o vacio, el ELSE del CASE ya no produce
--        '.../evento.html?slug=' (URL valida pero sin evento): cae a la raiz
--        del dominio. v1.0: H1 + H2b + H9 (p_nombre, p_qr_code con CASE).
-- ============================================================================
-- PROPOSITO
--   Desbloquear el canal de correo de recordatorios. La definicion de ADR-078
--   aborta SIEMPRE antes de enviar y antes de registrar, por lo que los
--   recordatorios automaticos nunca han enviado un solo correo en produccion.
--
-- HALLAZGO QUE CORRIGE (auditoria del canal de correo)
--   H1 (BLOQUEANTE) - adr078 linea ~112:
--     p_qr_code => ''   y p_qr_code es OBLIGATORIO dentro de la RPC
--     public.enviar_email_registro (adr076, linea 791:
--     fn_adr076_texto_limpio(p_qr_code, 'qr_code', 600, true)). Un string vacio
--     lanza SQLSTATE 22023 ANTES del INSERT en email_envios_log y ANTES del
--     bloque fail-open: la excepcion propaga, fn_enviar_recordatorios_pendientes
--     aborta entera, el job de pg_cron queda en 'failed' y no se envia ni se
--     registra nada.
--   H2b - adr078 linea ~111:
--     p_nombre => COALESCE(r.inscrito_nombre, '') y p_nombre NO es obligatorio
--     (adr076, linea 790: fn_adr076_texto_limpio(..., false)). Un NULL o vacio
--     devuelve NULL, jsonb_strip_nulls elimina la clave y la Edge Function
--     responde 400 "nombre es obligatorio": el inscrito sin nombre nunca recibe
--     el recordatorio (queda como error, no como fallo visible del job).
--
-- DECISION APROBADA (Opcion A: "el recordatorio SI lleva QR")
--   - p_nombre  -> COALESCE(NULLIF(btrim(i.nombre), ''), 'Asistente')
--   - p_qr_code -> CASE: si el qr_code del inscrito ya es una URL http(s) se
--                  respeta tal cual; si no (vacio, NULL o codigo corto), se usa
--                  el enlace canonico del evento por slug. v1.1: si el slug es
--                  NULL o vacio, cae a la raiz 'https://taquilladirecta.com/'
--                  en vez de dejar '...?slug=' sin evento. Ningun correo sale
--                  sin QR ni sin nombre: el fallback es un valor REAL y estable.
--
-- HALLAZGO H9 (por que CASE y NO COALESCE) - verificado en disco 2026-11-01
--   El COALESCE(NULLIF(btrim(qr_code), ''), ...) solo cubria NULL/vacio. Pero el
--   qr_code mayoritario NO es una URL: admin.html genera 'QR-' + UID() (codigo
--   corto), y registroaforo.html:704 y registroaforo.html:840 hacen lo mismo.
--   Con COALESCE, un 'QR-A1B2C3' no vacio no resolvia la entrega.
--   ACTUALIZADO v1.2 (2027-01-01), verificado en disco: la Edge Function
--   VIGENTE (supabase/functions/send-ticket-email/index.ts:353-361) ya NO
--   exige URL http(s). Acepta DOS formas: /^https?:\/\//i (index.ts:356) O el
--   codigo corto con prefijo 'QR-' (QR_CODE_PREFIX, index.ts:172 y :357), y
--   solo rechaza con 'qrCode_invalido' lo que no sea ninguna de las dos
--   (index.ts:358). Por tanto el CASE ya NO es imprescindible para que el
--   correo salga: un 'QR-A1B2C3' pasaria la Edge tal cual.
--   SE CONSERVA igual (decision v1.2) por dos razones: (a) valida la URL en el
--   origen, porque el CASE decide por FORMA (es URL http(s) o no), no por
--   VACIO; y (b) el enlace canonico del evento es una URL estable y
--   accionable en el cuerpo del correo, mientras que un 'QR-...' suelto
--   depende del render de la Edge. El CASE no cambia de forma ni de ramas.
--
-- ENDURECIMIENTO R1 + R2 (v1.2) + R3 (v1.3) - mismo validador, entrada ya limpia
--   fn_adr076_texto_limpio (adr076:443-451) RECHAZA con SQLSTATE 22023 todo
--   control C0 ([[:cntrl:]]: CR, LF, NUL, TAB, ESC) y todo control C1
--   (U+0080-U+009F). Esa excepcion NO la captura el bloque fail-open de adr076
--   (abre en adr076:869, es decir DESPUES de la validacion de :789-799), asi
--   que un solo inscrito con un control char en qr_code o nombre tiraba
--   fn_enviar_recordatorios_pendientes() completa: el job quedaba 'failed' y
--   ningun otro inscrito de la corrida recibia correo (R1).
--   R1: el qr_code del inscrito y el slug del evento se sanean de controles y
--       se truncan ANTES de llegar a la RPC (600 el qr_code; 554 el slug, que
--       es 600 menos los 46 chars del prefijo '.../evento.html?slug='). Un
--       qr_code largo (>600) o con control char ya no dispara 22023.
--   R2: el nombre se sanea de controles y se trunca a 120, que es el maximo
--       que acepta la Edge (MAX_NOMBRE_LEN, index.ts:155 y :350; por encima
--       responde 400). Si queda vacio tras sanear y btrim, cae a 'Asistente'.
--   Saneo con funciones NATIVAS, sin helpers nuevos: regexp_replace con la
--   MISMA clase POSIX que usa el validador ('[[:cntrl:]]' y '[\u0080-\u009F]')
--   y left() (cuenta caracteres, no bytes: no parte un UTF-8 multi-byte).
--   R3 (v1.3): el riesgo residual que la auditoria de v1.2 dejo abierto era
--       el resto de campos que van a fn_adr076_texto_limpio (adr076:789-798):
--       i.email, i.cedula, evento_nombre, evento_fecha, evento_hora y
--       evento_lugar. Se sanean igual (C0 + C1 + btrim) y se truncan con
--       left() a su p_max REAL, verificado en adr076:789-798:
--       email 254, cedula 32, evento_nombre 200, evento_fecha 80,
--       evento_hora 20, evento_lugar 200. (e.fecha y e.hora son columnas text:
--       adr073:130-131 les aplica btrim() directo, asi que el ::text del
--       SELECT es no-op y left() no puede romper un tipo fecha/hora.)
--       Los cinco campos NO obligatorios (todos menos email) aceptan NULL:
--       si quedan vacios tras sanear se pasa NULL, que es exactamente lo que
--       la RPC ya devolvia con un '' (fn_adr076_texto_limpio con
--       p_obligatorio = false, adr076:432-433). No requieren relleno.
--       p_email SI es obligatorio (adr076:789) y ademas la RPC lo valida por
--       FORMA (adr076:814) y por puntos consecutivos (adr076:819): los tres
--       controles lanzan 22023. NO se inventa direccion de relleno porque no
--       hay una valida en el esquema (config_recordatorios no tiene columna
--       de email; config_global solo guarda templates jsonb) y un dominio
--       reservado tipo 'example.invalid' provocaria un rebote real y dejaria
--       estado 'enviado' en email_envios_log de un correo que nadie recibio.
--       Si el email queda vacio o no pasa la forma tras sanear, la fila se
--       cuenta en 'errores' y se SALTEA (CONTINUE) sin llamar a la RPC: el
--       loop sigue vivo, no hay 22023 y no se escribe traza falsa.
--       La forma se pre-valida con el MISMO patron de adr076:814 copiado
--       verbatim; si ese patron cambia en adr076, esta copia debe seguirlo.
--   El escape '\u0080' se escribe en ASCII puro (6 bytes) y lo expande el
--   motor regex de Postgres, igual que en adr076:448. Nada de bytes > 127.
--   La firma de la funcion NO cambia: el saneo son variables locales.
--
-- COLUMNAS USADAS (verificadas contra las migraciones versionadas, ADR-006)
--   - eventos.slug      -> existe; la usa adr074 (linea 497: SELECT e.slug) y
--                          los seeds (WHERE slug = ...). Es el slug canonico de
--                          la landing publica: /evento.html?slug=<slug>.
--   - inscritos.qr_code -> existe; la usa adr076 (linea 1182: coalesce(i.qr_code,
--                          '')), adr068 y el runbook B9 (fixture con
--                          https://taquilladirecta.com/b9-smoke-ins).
--   - eventos.nombre/fecha/hora/ubicacion, inscritos.nombre/cedula/email:
--     identicas al original. Los alias e/i y los nombres de columna del SELECT
--     se conservan textualmente.
--
-- QUE NO CAMBIA (paridad con adr078)
--   - Firma, RETURNS jsonb, LANGUAGE plpgsql, SECURITY DEFINER.
--   - SET search_path = public, pg_temp.
--   - CTE/joins, predicados de ventana (+-2h), interruptor
--     config_recordatorios.activo (override por evento -> fila global -> true).
--   - Calculo de contadores (eventos/enviados/omitidos/errores) y jsonb de
--     retorno con run_at.
--   - REVOKE ALL ... FROM PUBLIC, anon, authenticated.
--   - GRANT EXECUTE ... TO service_role.
--   - Frontera de idempotencia: idempotency_key =
--     'recordatorio:<evento_id>:<inscrito_id>' (UNIQUE en email_envios_log).
--
-- UNICA DIFERENCIA ESTRUCTURAL RESPECTO AL ORIGINAL
--   El SELECT del FOR agrega dos columnas al record: e.slug AS evento_slug y
--   i.qr_code AS inscrito_qr. Son aditivas (no alteran el FROM/WHERE) y son
--   imprescindibles para construir los dos fallbacks. Ningun alias existente se
--   renombra.
--
-- CRON: NO SE RE-AGENDA (decision explicita)
--   El job 'recordatorios-horarios' ya existe y esta active; adr078 lo deja
--   programado y su smoke lo verifica. Re-ejecutar cron.schedule aqui abriria
--   una ventana innecesaria de doble agenda (unschedule + schedule) y, si el
--   archivo se corriera en paralelo con una corrida del job, podria perder el
--   slot. Esta migracion NO crea extensiones y NO toca cron.job: solo
--   reemplaza la funcion que el job ya invoca. La instruccion de re-agenda
--   queda comentada al final, por si algun dia se reconstruye el job desde cero.
--
-- FUERA DE ALCANCE (pendientes, NO tocados aqui)
--   - H3: un envio idempotente (estado 'omitido' por llave repetida) se cuenta
--         en el contador 'omitidos' junto con los omitidos por rate limit; el
--         desglose no distingue motivo.
--   - H4: ticketUrl / enlace de boleteria del cuerpo del correo.
--   - H5: typo de cabecera X-Origem en la Edge Function.
--   - WhatsApp: fuera de este ADR.
--   - R4 (residual, v1.3): la clave de idempotencia
--         'recordatorio:' || evento_id || ':' || inscrito_id NO se sanea: la
--         frontera de idempotencia queda intacta por decision explicita. Si
--         un evento_id o un inscrito_id trajera control C0/C1 o un largo
--         > 180, la clave pasaria el p_max de 200 (adr076:798) y lanzaria
--         22023. Se documenta como riesgo residual, no se toca aqui.
--
-- IDEMPOTENCIA DE LA MIGRACION (ADR-008)
--   CREATE OR REPLACE FUNCTION + REVOKE/GRANT: re-ejecutar el archivo entero es
--   no-op logico (misma definicion, mismos permisos).
--
-- CERO BORRADO
--   No hay DROP, TRUNCATE ni DELETE ejecutables. No se borran filas ni objetos.
--
-- ROLLBACK (comentado; restaurar la version anterior de la funcion)
--   La version anterior vive integra en migrations/adr078_cron_recordatorios.sql
--   (BLOQUE 2). Para volver atras, pegar ese archivo completo en el SQL Editor:
--   su CREATE OR REPLACE FUNCTION restaura el cuerpo con el bug H1 y su DO/cron
--   vuelve a agendar el mismo jobname (idempotente: unschedule + schedule).
--   Alternativa SIN tocar el cron: copiar SOLO el CREATE OR REPLACE FUNCTION y
--   el par REVOKE/GRANT de adr078 (lineas 59-146) y ejecutarlos.
--   No se documenta un DROP FUNCTION como rollback: dejaria al job apuntando a
--   una funcion inexistente y romperia cada corrida horaria.
-- ============================================================================

BEGIN;

-- ---------------------------------------------------------------------------
-- BLOQUE 1: FUNCION QUE DISPARA LOS RECORDATORIOS PENDIENTES (hotfix)
-- ---------------------------------------------------------------------------
-- SECURITY DEFINER: corre como owner para leer config_recordatorios (RLS sin
-- politicas) y ejecutar la RPC de ADR-076 por cada inscrito. search_path fijo.
CREATE OR REPLACE FUNCTION public.fn_enviar_recordatorios_pendientes()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
    v_margen   interval := interval '2 hours';
    v_eventos  integer := 0;
    v_ok       integer := 0;
    v_omitidos integer := 0;
    v_errores  integer := 0;
    r          record;
    v_resp     jsonb;
    -- v1.2 (R1/R2) y v1.3 (R3): copias saneadas antes de la RPC. Declararlas
    -- en el DECLARE NO toca la firma ni el RETURNS de la funcion.
    v_qr_txt    text;
    v_nombre    text;
    v_slug_txt  text;
    v_email_txt text;
    v_ced_txt   text;
    v_evnom_txt text;
    v_evfec_txt text;
    v_evhor_txt text;
    v_evlug_txt text;
BEGIN
    FOR r IN
        SELECT e.id              AS evento_id,
               e.slug            AS evento_slug,
               e.nombre          AS evento_nombre,
               e.fecha           AS evento_fecha,
               e.hora            AS evento_hora,
               e.ubicacion       AS evento_lugar,
               i.id              AS inscrito_id,
               i.nombre          AS inscrito_nombre,
               i.cedula          AS inscrito_cedula,
               i.email           AS inscrito_email,
               i.qr_code         AS inscrito_qr
        FROM public.eventos e
        JOIN public.inscritos i
          ON i.evento_id = e.id
        WHERE e.evento_inicio IS NOT NULL
          AND i.email IS NOT NULL
          AND btrim(i.email) <> ''
          AND e.evento_inicio BETWEEN
                now() + make_interval(hours => public.fn_horas_recordatorio(e.id)) - v_margen
            AND now() + make_interval(hours => public.fn_horas_recordatorio(e.id)) + v_margen
          AND COALESCE(
                (SELECT c.activo
                   FROM public.config_recordatorios c
                  WHERE c.evento_id = e.id
                  ORDER BY c.updated_at DESC, c.created_at ASC, c.id ASC
                  LIMIT 1),
                (SELECT c.activo
                   FROM public.config_recordatorios c
                  WHERE c.evento_id IS NULL
                  ORDER BY c.updated_at DESC, c.created_at ASC, c.id ASC
                  LIMIT 1),
                true
              ) = true
    LOOP
        v_eventos := v_eventos + 1;

        -- ------------------------------------------------------------------
        -- R1/R2 (v1.2): saneo de controles ANTES de la RPC.
        -- La validacion de adr076:789-799 lanza 22023 ante cualquier control
        -- C0/C1 y esa excepcion no se captura (el fail-open abre en adr076:869,
        -- despues): un solo inscrito con control char en qr_code/nombre
        -- abortaba el loop completo. Se limpia con la MISMA clase POSIX que
        -- valida el validador y se trunca a su p_max, de modo que ningun valor
        -- pueda volver a disparar 22023 por control ni por longitud.
        -- ------------------------------------------------------------------
        v_qr_txt := left(
                        btrim(
                            regexp_replace(
                                regexp_replace(COALESCE(r.inscrito_qr, ''),
                                    '[[:cntrl:]]', '', 'g'),
                                '[\u0080-\u009F]', '', 'g')),
                        600);

        -- 554 = 600 (p_max de qr_code) - 46 (largo del prefijo
        -- 'https://taquilladirecta.com/evento.html?slug=').
        v_slug_txt := left(
                          btrim(
                              regexp_replace(
                                  regexp_replace(COALESCE(r.evento_slug, ''),
                                      '[[:cntrl:]]', '', 'g'),
                                  '[\u0080-\u009F]', '', 'g')),
                          554);

        v_nombre := left(
                        btrim(
                            regexp_replace(
                                regexp_replace(COALESCE(r.inscrito_nombre, ''),
                                    '[[:cntrl:]]', '', 'g'),
                                '[\u0080-\u009F]', '', 'g')),
                        120);
        IF v_nombre = '' THEN
            v_nombre := 'Asistente';
        END IF;

        -- ------------------------------------------------------------------
        -- R3 (v1.3): el mismo saneo para los campos que la auditoria de v1.2
        -- dejo como riesgo residual. Todos llegan a fn_adr076_texto_limpio
        -- (adr076:789-798), que lanza 22023 ante control C0/C1 o largo
        -- > p_max; esa excepcion no la captura nadie y tumbaba el loop.
        -- ------------------------------------------------------------------
        v_email_txt := left(
                           btrim(
                               regexp_replace(
                                   regexp_replace(COALESCE(r.inscrito_email, ''),
                                       '[[:cntrl:]]', '', 'g'),
                                   '[\u0080-\u009F]', '', 'g')),
                           254);

        -- p_email es OBLIGATORIO (adr076:789) y ademas la RPC lo valida por
        -- FORMA (adr076:814) y por puntos consecutivos (adr076:819). No se
        -- inventa direccion de relleno (ver cabecera, R3): si el email no
        -- sirve, la fila se cuenta en 'errores' y se salta sin llamar a la
        -- RPC. El loop sigue vivo y no se escribe traza falsa.
        IF COALESCE(v_email_txt, '') = ''
           OR v_email_txt !~ '^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'
           OR position('..' IN v_email_txt) > 0
        THEN
            v_errores := v_errores + 1;
            CONTINUE;
        END IF;

        -- Campos NO obligatorios (p_obligatorio = false en adr076:790-797):
        -- un NULL es legal y equivale al '' que la RPC ya normalizaba a NULL
        -- (fn_adr076_texto_limpio, adr076:432-433). No necesitan relleno.
        v_ced_txt := NULLIF(left(
                             btrim(
                                 regexp_replace(
                                     regexp_replace(COALESCE(r.inscrito_cedula, ''),
                                         '[[:cntrl:]]', '', 'g'),
                                     '[\u0080-\u009F]', '', 'g')),
                             32), '');

        v_evnom_txt := NULLIF(left(
                               btrim(
                                   regexp_replace(
                                       regexp_replace(COALESCE(r.evento_nombre, ''),
                                           '[[:cntrl:]]', '', 'g'),
                                       '[\u0080-\u009F]', '', 'g')),
                               200), '');

        v_evfec_txt := NULLIF(left(
                               btrim(
                                   regexp_replace(
                                       regexp_replace(COALESCE(r.evento_fecha::text, ''),
                                           '[[:cntrl:]]', '', 'g'),
                                       '[\u0080-\u009F]', '', 'g')),
                               80), '');

        v_evhor_txt := NULLIF(left(
                               btrim(
                                   regexp_replace(
                                       regexp_replace(COALESCE(r.evento_hora::text, ''),
                                           '[[:cntrl:]]', '', 'g'),
                                       '[\u0080-\u009F]', '', 'g')),
                               20), '');

        v_evlug_txt := NULLIF(left(
                               btrim(
                                   regexp_replace(
                                       regexp_replace(COALESCE(r.evento_lugar, ''),
                                           '[[:cntrl:]]', '', 'g'),
                                       '[\u0080-\u009F]', '', 'g')),
                               200), '');

        -- H1: p_qr_code es OBLIGATORIO en la RPC (adr076 L791).
        -- H9: el CASE por forma (URL http(s) o no) se conserva aunque la Edge
        -- vigente (index.ts:353-361) acepte tambien el codigo corto 'QR-...':
        -- valida la URL en el origen y garantiza un enlace canonico y estable
        -- al evento. Si el slug falta o queda vacio tras sanear, cae a la raiz
        -- del dominio (v1.1: nunca una URL con '?slug=' vacio).
        -- H2b: p_nombre vacio/NULL se convierte en 'Asistente' para que la clave
        -- nunca desaparezca del jsonb (jsonb_strip_nulls) y la Edge Function no
        -- responda 400.
        v_resp := public.enviar_email_registro(
            p_email             => v_email_txt,
            p_nombre            => v_nombre,
            p_qr_code           => CASE
                                       WHEN v_qr_txt ~* '^https?://'
                                         THEN v_qr_txt
                                       ELSE CASE
                                                WHEN v_slug_txt <> ''
                                                  THEN 'https://taquilladirecta.com/evento.html?slug='
                                                       || v_slug_txt
                                                ELSE 'https://taquilladirecta.com/'
                                            END
                                   END,
            -- v1.3 (R3): los cuatro campos de evento y la cedula van saneados
            -- y truncados a su p_max; NULL (no '') cuando quedan vacios.
            p_evento_nombre     => v_evnom_txt,
            p_evento_fecha      => v_evfec_txt,
            p_evento_hora       => v_evhor_txt,
            p_evento_lugar      => v_evlug_txt,
            p_idempotency_key   => 'recordatorio:' || r.evento_id || ':' || r.inscrito_id,
            p_tipo              => 'recordatorio',
            p_cedula            => v_ced_txt,
            p_evento_id         => r.evento_id,
            p_inscrito_id       => r.inscrito_id,
            p_bypass_rate_limit => true
        );

        IF COALESCE((v_resp ->> 'ok')::boolean, false) THEN
            v_ok := v_ok + 1;
        ELSIF COALESCE(v_resp ->> 'estado', '') = 'omitido' THEN
            v_omitidos := v_omitidos + 1;
        ELSE
            v_errores := v_errores + 1;
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'eventos',   v_eventos,
        'enviados',  v_ok,
        'omitidos',  v_omitidos,
        'errores',   v_errores,
        'run_at',    now()
    );
END;
$fn$;

-- Solo el proceso programado (owner / service_role) la corre. Nada de anon.
-- Se repiten porque CREATE OR REPLACE conserva los permisos previos: el par es
-- la fuente de verdad auditable y re-ejecutarlo es no-op.
REVOKE ALL ON FUNCTION public.fn_enviar_recordatorios_pendientes() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_enviar_recordatorios_pendientes() TO service_role;

-- Recarga del schema cache de PostgREST (mismo cierre que adr078 BLOQUE 4).
NOTIFY pgrst, 'reload schema';

COMMIT;

-- ===========================================================================
-- VERIFICACION POST-APLICACION (comentada; la corre el humano en el SQL Editor)
-- Runbook de referencia: Sistema QR desarrollo/runbooks/B9-smoke-email.md
--   - Seccion 4: fixtures aislados (evento 'b9-smoke-evt' en ventana + inscrito
--     de prueba con correo real).
--   - Seccion 5 "PASO 2 - Corrida forzada del cron (mide H1)": es exactamente
--     (1) de aqui abajo. Antes del hotfix esa consulta devolvia SQLSTATE 22023;
--     despues debe devolver el jsonb.
--
-- (1) Corrida manual sobre el evento en ventana. Esperado: jsonb, NO error.
--     Si no hay eventos en ventana devuelve {"eventos":0,...} y NO prueba nada:
--     crear primero los fixtures del runbook B9 seccion 4.
--     SELECT public.fn_enviar_recordatorios_pendientes();
--
-- (2) Traza del envio del recordatorio (debe aparecer 1 fila por inscrito):
--     SELECT idempotency_key, evento_id, inscrito_id, destinatario, tipo,
--            estado, intentos, error_texto, pg_net_request_id,
--            created_at, enviado_at
--     FROM public.email_envios_log
--     WHERE tipo = 'recordatorio'
--     ORDER BY created_at DESC
--     LIMIT 20;
--
-- (3) Solo la corrida recien hecha (aisla el resultado del historico):
--     SELECT destinatario, estado, error_texto, enviado_at
--     FROM public.email_envios_log
--     WHERE tipo = 'recordatorio'
--       AND created_at > now() - interval '15 minutes'
--     ORDER BY created_at DESC;
--
-- (4) El job sigue existiendo, activo y sin duplicados:
--     SELECT jobid, jobname, schedule, active
--     FROM cron.job WHERE jobname = 'recordatorios-horarios';
--     -- Esperado: exactamente 1 fila, active = true.
--
-- (5) Ultima corrida del job (tras la siguiente hora en punto + 5 min):
--     SELECT jobid, status, return_message, start_time
--     FROM cron.job_run_details
--     WHERE jobid = (SELECT jobid FROM cron.job WHERE jobname = 'recordatorios-horarios')
--     ORDER BY start_time DESC LIMIT 5;
--     -- Esperado: status = 'succeeded' (antes: 'failed' con 22023).
--
-- (6) Camino degradado (R1 + R2 de v1.2): 2 inserts de fixture y corrida.
--     ALCANCE OBLIGATORIO: SOLO sobre el evento del smoke 'b9-smoke-evt'. NO
--     ejecutar en un evento real ni cambiar el WHERE evento_id = 'b9-smoke-evt'.
--     Cada INSERT copia la fila molde de ESE evento (jsonb_populate_record
--     respeta tipos y NOT NULL) y sobrescribe solo id/email/cedula/nombre/
--     qr_code. Para dejar una columna en NULL se usa 'null'::jsonb: un NULL de
--     SQL en jsonb_set anula el documento entero y el INSERT fallaria.
--
--     BEGIN;
--     -- 6.1 nombre NULL y qr_code NULL -> 'Asistente' + enlace del evento.
--     INSERT INTO public.inscritos
--     SELECT (q.r).*
--     FROM (
--       SELECT jsonb_populate_record(
--                NULL::public.inscritos,
--                jsonb_set(
--                  jsonb_set(
--                    jsonb_set(
--                      jsonb_set(
--                        jsonb_set(to_jsonb(s),
--                          '{id}',        to_jsonb(gen_random_uuid()::text)),
--                        '{email}',       to_jsonb('PON_AQUI_TU_CORREO@gmail.com'::text)),
--                      '{cedula}',        to_jsonb('999999901'::text)),
--                    '{nombre}',          'null'::jsonb),
--                  '{qr_code}',           'null'::jsonb)
--              ) AS r
--       FROM (SELECT * FROM public.inscritos
--             WHERE evento_id = 'b9-smoke-evt' ORDER BY ctid LIMIT 1) s
--     ) q;
--
--     -- 6.2 qr_code con codigo corto 'QR-TEST01' (NO es URL) -> el CASE manda
--     --     el enlace canonico del evento por slug.
--     INSERT INTO public.inscritos
--     SELECT (q.r).*
--     FROM (
--       SELECT jsonb_populate_record(
--                NULL::public.inscritos,
--                jsonb_set(
--                  jsonb_set(
--                    jsonb_set(
--                      jsonb_set(
--                        jsonb_set(to_jsonb(s),
--                          '{id}',        to_jsonb(gen_random_uuid()::text)),
--                        '{email}',       to_jsonb('PON_AQUI_TU_CORREO@gmail.com'::text)),
--                      '{cedula}',        to_jsonb('999999902'::text)),
--                    '{nombre}',          to_jsonb('B9 Degradado'::text)),
--                  '{qr_code}',           to_jsonb('QR-TEST01'::text))
--              ) AS r
--       FROM (SELECT * FROM public.inscritos
--             WHERE evento_id = 'b9-smoke-evt' ORDER BY ctid LIMIT 1) s
--     ) q;
--     COMMIT;
--
--     -- 6.3 Repetir (1). Esperado: jsonb con eventos >= 1 y enviados >= 1 por
--     --     cada fixture nuevo (ningun SQLSTATE 22023).
--     SELECT public.fn_enviar_recordatorios_pendientes();
--
--     -- 6.4 SELECT esperado: 1 fila por fixture, estado 'enviado', y ni 22023
--     --     ni 'nombre es obligatorio' en error_texto.
--     SELECT idempotency_key, destinatario, estado, error_texto, enviado_at
--     FROM public.email_envios_log
--     WHERE tipo = 'recordatorio'
--       AND created_at > now() - interval '15 minutes'
--     ORDER BY created_at DESC;
--     -- Esperado: estado = 'enviado' en las 2 filas nuevas; error_texto NULL.
--
-- (7) ASCII-safety del archivo (debe dar 0 coincidencias):
--     Select-String -Path migrations/adr078b_fix_cron_recordatorios.sql -Pattern '[^\x00-\x7F]'
--
-- (8) Paridad estructural y permisos de la funcion reemplazada. Solo lectura.
--     v1.3: se agrega la ultima columna (saneo_r3) para cubrir el saneo nuevo
--     con un literal que NO cambia si se reescribe el cuerpo: la clase POSIX
--     [[:cntrl:]] tiene que estar en el fuente de la funcion.
--     Esperado, en este orden, en una sola fila:
--       true | {search_path=public, pg_temp} | true | true | false | false | true | true
--     SELECT p.prosecdef                                                    AS secdef,
--            p.proconfig                                                    AS config,
--            pg_get_functiondef(p.oid)
--                LIKE '%https://taquilladirecta.com/%'                      AS url_dominio,
--            pg_get_functiondef(p.oid) LIKE '%Asistente%'                   AS fallback_nombre,
--            has_function_privilege('anon',
--                'public.fn_enviar_recordatorios_pendientes()', 'EXECUTE')  AS anon_puede,
--            has_function_privilege('authenticated',
--                'public.fn_enviar_recordatorios_pendientes()', 'EXECUTE')  AS authenticated_puede,
--            has_function_privilege('service_role',
--                'public.fn_enviar_recordatorios_pendientes()', 'EXECUTE')  AS service_role_puede,
--            pg_get_functiondef(p.oid) LIKE '%[[:cntrl:]]%'                 AS saneo_r3
--     FROM pg_proc p
--     JOIN pg_namespace n ON n.oid = p.pronamespace
--     WHERE n.nspname = 'public'
--       AND p.proname = 'fn_enviar_recordatorios_pendientes'
--       AND p.pronargs = 0;
--     -- Lectura: secdef = SECURITY DEFINER; config = search_path fijo;
--     -- el cuerpo conserva el dominio del enlace y el fallback de nombre;
--     -- anon y authenticated NO pueden ejecutarla; service_role SI;
--     -- saneo_r3 = el cuerpo trae la clase POSIX de saneo (R1/R2/R3).
-- ===========================================================================
-- RE-AGENDA DEL CRON (comentado a proposito; NO ejecutar en este hotfix)
--   El job ya existe y esta active. Solo si se reconstruye desde cero:
--   -- SELECT cron.unschedule('recordatorios-horarios');   -- si existiera
--   -- SELECT cron.schedule('recordatorios-horarios', '5 * * * *',
--   --        'SELECT public.fn_enviar_recordatorios_pendientes();');
--   -- Y solo entonces: CREATE EXTENSION IF NOT EXISTS pg_cron;
-- ===========================================================================
