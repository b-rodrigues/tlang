/* src/ffi/arrow_stubs.c */
/* C FFI stubs for Apache Arrow C GLib integration.                       */
/* These stubs bridge OCaml to the Arrow C GLib (GObject-based) library.  */
/*                                                                        */
/* DEPENDENCIES: arrow-glib (pkg-config: arrow-glib)                      */
/*   Install via: nix develop (flake.nix includes arrow-glib)             */

#include <arrow-glib/arrow-glib.h>
#include <parquet-glib/parquet-glib.h>
#include <caml/mlvalues.h>
#include <caml/memory.h>
#include <caml/alloc.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/bigarray.h>
#include <math.h>
#include <stdint.h>

/* Arrow C Data Interface struct for creating timestamp types with
   the correct timezone string, bypassing GLib timezone resolution.
   See: https://arrow.apache.org/docs/format/CDataInterface.html */
struct ArrowSchema_ {
  const char *format;
  const char *name;
  const char *metadata;
  int64_t flags;
  int64_t n_children;
  struct ArrowSchema_ **children;
  struct ArrowSchema_ *dictionary;
  void (*release)(struct ArrowSchema_ *);
  void *private_data;
};

static void release_tmp_arrow_schema(struct ArrowSchema_ *schema) {
  if (schema->release) {
    g_free((gchar *)schema->format);
    g_free((gchar *)schema->name);
    schema->release = NULL;
  }
}

/* Create a GArrowTimestampDataType with the given unit and timezone string.
   Uses the Arrow C Data Interface to bypass GLib's timezone database
   (g_time_zone_new_identifier may fall back to UTC for non-UTC timezones
   when the IANA database is not accessible). */
static GArrowDataType *create_timestamp_data_type_with_tz_string(
    GArrowTimeUnit unit, const gchar *tz_str) {
  const gchar *unit_prefix;
  switch (unit) {
    case GARROW_TIME_UNIT_SECOND: unit_prefix = "tss"; break;
    case GARROW_TIME_UNIT_MILLI:  unit_prefix = "tsm"; break;
    case GARROW_TIME_UNIT_MICRO:  unit_prefix = "tsu"; break;
    case GARROW_TIME_UNIT_NANO:   unit_prefix = "tsn"; break;
    default: return NULL;
  }

  gchar *format;
  if (tz_str != NULL && tz_str[0] != '\0') {
    format = g_strdup_printf("%s:%s", unit_prefix, tz_str);
  } else {
    format = g_strdup(unit_prefix);
  }

  struct ArrowSchema_ schema;
  memset(&schema, 0, sizeof(schema));
  schema.format = format;
  schema.name = g_strdup("");
  schema.release = release_tmp_arrow_schema;

  GArrowDataType *result = NULL;
  GError *error = NULL;
  result = garrow_data_type_import(&schema, &error);
  if (error) g_error_free(error);
  if (result == NULL) {
    if (schema.release) schema.release(&schema);
    GTimeZone *tz = (tz_str != NULL && tz_str[0] != '\0')
      ? g_time_zone_new_identifier(tz_str)
      : NULL;
    result = (GArrowDataType *)garrow_timestamp_data_type_new(unit, tz);
    if (tz) g_time_zone_unref(tz);
  }
  return result;
}

/* Extract the timezone identifier string from a GArrowTimestampDataType.
   First tries the "time-zone" GObject property (GTimeZone identifier),
   then falls back to parsing the type's string representation to handle
   cases where GLib's timezone database is not available. */
static gchar *extract_arrow_timezone_identifier(GArrowDataType *dtype) {
  if (!GARROW_IS_TIMESTAMP_DATA_TYPE(dtype)) return NULL;

  GTimeZone *time_zone = NULL;
  g_object_get(G_OBJECT(dtype), "time-zone", &time_zone, NULL);

  const gchar *identifier = NULL;
  if (time_zone != NULL) {
    identifier = g_time_zone_get_identifier(time_zone);
  }

  if (identifier != NULL && g_utf8_strlen(identifier, -1) > 0) {
    gchar *result = g_strdup(identifier);
    if (time_zone != NULL) g_time_zone_unref(time_zone);
    return result;
  }

  /* Fallback: parse the type's string representation.
     Arrow C++ ToString() format examples:
       timestamp[us]                    — no timezone
       timestamp[us, Europe/Paris]      — with timezone (Arrow >= 19)
       timestamp[ms, tz=America/NY]     — with timezone (Arrow < 19) */
  gchar *result = NULL;
  gchar *type_str = garrow_data_type_to_string(dtype);
  if (type_str != NULL) {
    gchar *bracket = g_strstr_len(type_str, -1, "[");
    if (bracket != NULL) {
      gchar *comma = g_strstr_len(bracket, -1, ", ");
      if (comma != NULL) {
        comma += 2;
        gchar *close = g_strstr_len(comma, -1, "]");
        if (close != NULL && close > comma) {
          result = g_strndup(comma, close - comma);
          /* If result starts with "tz=", strip the prefix */
          if (g_str_has_prefix(result, "tz=")) {
            gchar *old = result;
            result = g_strdup(result + 3);
            g_free(old);
          }
        }
      }
    }
    g_free(type_str);
  }

  if (time_zone != NULL) {
    g_time_zone_unref(time_zone);
  }

  return result;
}

/* ===================================================================== */
/* Memory Management                                                     */
/* ===================================================================== */

/* Free Arrow table when OCaml GC collects it */
CAMLprim value caml_arrow_table_free(value v_ptr) {
  CAMLparam1(v_ptr);
  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  if (table != NULL) {
    g_object_unref(table);
  }
  CAMLreturn(Val_unit);
}

/* ===================================================================== */
/* Table Queries                                                         */
/* ===================================================================== */

/* Get number of rows */
CAMLprim value caml_arrow_table_num_rows(value v_ptr) {
  CAMLparam1(v_ptr);
  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  gint64 nrows = garrow_table_get_n_rows(table);
  CAMLreturn(Val_int(nrows));
}

/* Get number of columns */
CAMLprim value caml_arrow_table_num_columns(value v_ptr) {
  CAMLparam1(v_ptr);
  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  guint ncols = garrow_table_get_n_columns(table);
  CAMLreturn(Val_int(ncols));
}

/* ===================================================================== */
/* Schema Extraction                                                     */
/* ===================================================================== */

/* Get schema as list of (name, type_tag, timezone) tuples.
   type_tag: 0=Int64, 1=Float64, 2=Boolean, 3=String,
             4=Dictionary, 5=List, 6=Null, 7=Date, 8=Timestamp */
CAMLprim value caml_arrow_table_get_schema(value v_ptr) {
  CAMLparam1(v_ptr);
  CAMLlocal4(v_result, v_col, v_cons, v_tz);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  GArrowSchema *schema = garrow_table_get_schema(table);
  guint ncols = garrow_schema_n_fields(schema);

  /* Build OCaml list of (name, type_tag, timezone) tuples — build in reverse then reverse */
  v_result = Val_emptylist;
  for (gint i = ncols - 1; i >= 0; i--) {
    GArrowField *field = garrow_schema_get_field(schema, i);
    const gchar *name = garrow_field_get_name(field);
    GArrowDataType *dtype = garrow_field_get_data_type(field);

    /* Map Arrow type to T arrow_type tag */
    int type_tag;
    v_tz = Val_none;
    if (GARROW_IS_INT8_DATA_TYPE(dtype) || GARROW_IS_INT16_DATA_TYPE(dtype) ||
        GARROW_IS_INT32_DATA_TYPE(dtype) || GARROW_IS_INT64_DATA_TYPE(dtype) ||
        GARROW_IS_UINT8_DATA_TYPE(dtype) || GARROW_IS_UINT16_DATA_TYPE(dtype) ||
        GARROW_IS_UINT32_DATA_TYPE(dtype) || GARROW_IS_UINT64_DATA_TYPE(dtype))
                                                  type_tag = 0; /* ArrowInt64 */
    else if (GARROW_IS_DOUBLE_DATA_TYPE(dtype))   type_tag = 1; /* ArrowFloat64 */
    else if (GARROW_IS_BOOLEAN_DATA_TYPE(dtype))  type_tag = 2; /* ArrowBoolean */
    else if (GARROW_IS_STRING_DATA_TYPE(dtype) ||
             GARROW_IS_LARGE_STRING_DATA_TYPE(dtype))
                                                  type_tag = 3; /* ArrowString */
    else if (GARROW_IS_DICTIONARY_DATA_TYPE(dtype))
                                                  type_tag = 4; /* ArrowDictionary */
    else if (GARROW_IS_LIST_DATA_TYPE(dtype))     type_tag = 5; /* ArrowList */
    else if (GARROW_IS_DATE32_DATA_TYPE(dtype) ||
             GARROW_IS_DATE64_DATA_TYPE(dtype))   type_tag = 7; /* ArrowDate */
    else if (GARROW_IS_TIMESTAMP_DATA_TYPE(dtype)) { /* ArrowTimestamp */
      type_tag = 8;
      gchar *tz_identifier = extract_arrow_timezone_identifier(dtype);
      if (tz_identifier != NULL) {
        v_tz = caml_alloc(1, 0);
        Store_field(v_tz, 0, caml_copy_string(tz_identifier));
        g_free(tz_identifier);
      }
    }
    else                                          type_tag = 6; /* ArrowNull */

    /* Create tuple (name, type_tag, timezone) */
    v_col = caml_alloc(3, 0);
    Store_field(v_col, 0, caml_copy_string(name));
    Store_field(v_col, 1, Val_int(type_tag));
    Store_field(v_col, 2, v_tz);

    /* Cons onto list */
    v_cons = caml_alloc(2, 0);
    Store_field(v_cons, 0, v_col);
    Store_field(v_cons, 1, v_result);
    v_result = v_cons;

    /* dtype is transfer-none (borrowed); do not unref */
    g_object_unref(field);
  }

  g_object_unref(schema);
  CAMLreturn(v_result);
}

/* Get nested struct field schema for a list column as
   Some((name, type_tag, timezone) list) or None if the column is not List<Struct>. */
CAMLprim value caml_arrow_table_get_list_field_schema(value v_ptr, value v_col_name) {
  CAMLparam2(v_ptr, v_col_name);
  CAMLlocal5(v_result, v_field_tuple, v_cons, v_tz, v_some);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  if (idx < 0) {
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GArrowField *field = garrow_schema_get_field(schema, idx);
  g_object_unref(schema);
  if (field == NULL) {
    CAMLreturn(Val_none);
  }

  GArrowDataType *dtype = garrow_field_get_data_type(field);
  if (!GARROW_IS_LIST_DATA_TYPE(dtype)) {
    g_object_unref(field);
    CAMLreturn(Val_none);
  }

  GArrowField *value_field = garrow_list_data_type_get_field(GARROW_LIST_DATA_TYPE(dtype));
  if (value_field == NULL) {
    g_object_unref(field);
    CAMLreturn(Val_none);
  }

  GArrowDataType *value_dtype = garrow_field_get_data_type(value_field);
  if (!GARROW_IS_STRUCT_DATA_TYPE(value_dtype)) {
    g_object_unref(value_field);
    g_object_unref(field);
    CAMLreturn(Val_none);
  }

  GArrowStructDataType *struct_dtype = GARROW_STRUCT_DATA_TYPE(value_dtype);
  int n_fields = garrow_struct_data_type_get_n_fields(struct_dtype);
  v_result = Val_emptylist;

  for (int i = n_fields - 1; i >= 0; i--) {
    GArrowField *sub_field = garrow_struct_data_type_get_field(struct_dtype, i);
    const gchar *sub_name = garrow_field_get_name(sub_field);
    GArrowDataType *sub_dtype = garrow_field_get_data_type(sub_field);

    int type_tag;
    v_tz = Val_none;
    if (GARROW_IS_INT8_DATA_TYPE(sub_dtype) || GARROW_IS_INT16_DATA_TYPE(sub_dtype) ||
        GARROW_IS_INT32_DATA_TYPE(sub_dtype) || GARROW_IS_INT64_DATA_TYPE(sub_dtype) ||
        GARROW_IS_UINT8_DATA_TYPE(sub_dtype) || GARROW_IS_UINT16_DATA_TYPE(sub_dtype) ||
        GARROW_IS_UINT32_DATA_TYPE(sub_dtype) || GARROW_IS_UINT64_DATA_TYPE(sub_dtype))
                                                   type_tag = 0;
    else if (GARROW_IS_DOUBLE_DATA_TYPE(sub_dtype))   type_tag = 1;
    else if (GARROW_IS_BOOLEAN_DATA_TYPE(sub_dtype))  type_tag = 2;
    else if (GARROW_IS_STRING_DATA_TYPE(sub_dtype) ||
             GARROW_IS_LARGE_STRING_DATA_TYPE(sub_dtype))
                                                   type_tag = 3;
    else if (GARROW_IS_DICTIONARY_DATA_TYPE(sub_dtype))
                                                   type_tag = 4;
    else if (GARROW_IS_LIST_DATA_TYPE(sub_dtype))     type_tag = 5;
    else if (GARROW_IS_DATE32_DATA_TYPE(sub_dtype) ||
             GARROW_IS_DATE64_DATA_TYPE(sub_dtype))   type_tag = 7;
    else if (GARROW_IS_TIMESTAMP_DATA_TYPE(sub_dtype)) {
                                                   type_tag = 8;
      gchar *tz_identifier = extract_arrow_timezone_identifier(sub_dtype);
      if (tz_identifier != NULL) {
        v_tz = caml_alloc(1, 0);
        Store_field(v_tz, 0, caml_copy_string(tz_identifier));
        g_free(tz_identifier);
      }
    }
    else                                           type_tag = 6;

    v_field_tuple = caml_alloc(3, 0);
    Store_field(v_field_tuple, 0, caml_copy_string(sub_name));
    Store_field(v_field_tuple, 1, Val_int(type_tag));
    Store_field(v_field_tuple, 2, v_tz);

    v_cons = caml_alloc(2, 0);
    Store_field(v_cons, 0, v_field_tuple);
    Store_field(v_cons, 1, v_result);
    v_result = v_cons;
  }

  g_object_unref(value_field);
  g_object_unref(field);

  v_some = caml_alloc(1, 0);
  Store_field(v_some, 0, v_result);
  CAMLreturn(v_some);
}

/* ===================================================================== */
/* Column Data Extraction                                                */
/* ===================================================================== */

/* Get a column's combined array pointer by name.
   For multi-chunk columns, combines all chunks into a single contiguous
   array so that column reading functions receive complete data.
   Returns Some(nativeint) or None. */
CAMLprim value caml_arrow_table_get_column_data_by_name(value v_ptr, value v_col_name) {
  CAMLparam2(v_ptr, v_col_name);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);

  /* Use schema to find column index by name */
  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (idx < 0) {
    CAMLreturn(Val_none);
  }

  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, idx);
  if (chunked == NULL) {
    CAMLreturn(Val_none);
  }

  guint n_chunks = garrow_chunked_array_get_n_chunks(chunked);
  if (n_chunks == 0) {
    g_object_unref(chunked);
    CAMLreturn(Val_none);
  }

  GArrowArray *array = NULL;

  if (n_chunks == 1) {
    array = garrow_chunked_array_get_chunk(chunked, 0);
    /* garrow_chunked_array_get_chunk returns a borrowed reference (transfer none).
       The explicit g_object_ref keeps the chunk alive after chunked is unreffed
       below. */
    if (array) g_object_ref(array);
  } else {
    GError *error = NULL;
    GArrowArray *combined = garrow_chunked_array_combine(chunked, &error);
    if (combined != NULL) {
      array = combined;
    } else {
      if (error) g_error_free(error);
      array = garrow_chunked_array_get_chunk(chunked, 0);
      if (array) g_object_ref(array);
    }
  }

  g_object_unref(chunked);

  if (array == NULL) {
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0); /* Some(...) */
  Store_field(v_result, 0, caml_copy_nativeint((intnat)array));

  /* Note: the returned GArrowArray* has one reference.
     Column reading functions (caml_arrow_read_*_column) are responsible
     for calling g_object_unref(array) after copying data.
     Zero-copy bigarray functions intentionally do NOT unref, keeping
     the array alive for the lifetime of the bigarray view. */
  CAMLreturn(v_result);
}

/* Read an Int64 column into an OCaml int option array.
   The caller-supplied GArrowArray* is unreffed after data is fully copied
   into the OCaml heap, preventing the reference leak from
   garrow_chunked_array_get_chunk(). */
CAMLprim value caml_arrow_read_int64_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal2(v_result, v_some);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  gint64 length = garrow_array_get_length(array);

  v_result = caml_alloc(length, 0);

  GArrowInt64Array *int64_array = GARROW_IS_INT64_ARRAY(array) ? GARROW_INT64_ARRAY(array) : NULL;
  GArrowInt32Array *int32_array = GARROW_IS_INT32_ARRAY(array) ? GARROW_INT32_ARRAY(array) : NULL;
  GArrowInt16Array *int16_array = GARROW_IS_INT16_ARRAY(array) ? GARROW_INT16_ARRAY(array) : NULL;
  GArrowInt8Array  *int8_array  = GARROW_IS_INT8_ARRAY(array)  ? GARROW_INT8_ARRAY(array)  : NULL;
  GArrowUInt64Array *uint64_array = GARROW_IS_UINT64_ARRAY(array) ? GARROW_UINT64_ARRAY(array) : NULL;
  GArrowUInt32Array *uint32_array = GARROW_IS_UINT32_ARRAY(array) ? GARROW_UINT32_ARRAY(array) : NULL;
  GArrowUInt16Array *uint16_array = GARROW_IS_UINT16_ARRAY(array) ? GARROW_UINT16_ARRAY(array) : NULL;
  GArrowUInt8Array  *uint8_array  = GARROW_IS_UINT8_ARRAY(array)  ? GARROW_UINT8_ARRAY(array)  : NULL;

  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i)) {
      Store_field(v_result, i, Val_none);
    } else {
      gint64 val = 0;
      if (int64_array)      val = garrow_int64_array_get_value(int64_array, i);
      else if (int32_array) val = garrow_int32_array_get_value(int32_array, i);
      else if (int16_array) val = garrow_int16_array_get_value(int16_array, i);
      else if (int8_array)  val = garrow_int8_array_get_value(int8_array, i);
      else if (uint64_array) {
        guint64 u = garrow_uint64_array_get_value(uint64_array, i);
        val = (u > (guint64)G_MAXINT64) ? G_MAXINT64 : (gint64)u;
      }
      else if (uint32_array) val = (gint64)garrow_uint32_array_get_value(uint32_array, i);
      else if (uint16_array) val = (gint64)garrow_uint16_array_get_value(uint16_array, i);
      else if (uint8_array)  val = (gint64)garrow_uint8_array_get_value(uint8_array, i);

      v_some = caml_alloc(1, 0); /* Some(...) */
      Store_field(v_some, 0, Val_long(val));
      Store_field(v_result, i, v_some);
    }
  }

  /* Release the reference obtained from garrow_chunked_array_get_chunk().
     The parent GArrowTable still holds its own reference chain
     (table → chunked_array → chunk), so the underlying data remains alive. */
  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read a Float64 (double) column into an OCaml float option array.
   Unrefs the GArrowArray after copying all data. */
CAMLprim value caml_arrow_read_float64_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal2(v_result, v_some);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  gint64 length = garrow_array_get_length(array);

  v_result = caml_alloc(length, 0);

  GArrowDoubleArray *dbl_array = GARROW_DOUBLE_ARRAY(array);
  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i)) {
      Store_field(v_result, i, Val_none);
    } else {
      gdouble val = garrow_double_array_get_value(dbl_array, i);
      v_some = caml_alloc(1, 0); /* Some(...) */
      Store_field(v_some, 0, caml_copy_double(val));
      Store_field(v_result, i, v_some);
    }
  }

  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read a Boolean column into an OCaml bool option array.
   Unrefs the GArrowArray after copying all data. */
CAMLprim value caml_arrow_read_boolean_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal2(v_result, v_some);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  gint64 length = garrow_array_get_length(array);

  v_result = caml_alloc(length, 0);

  GArrowBooleanArray *bool_array = GARROW_BOOLEAN_ARRAY(array);
  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i)) {
      Store_field(v_result, i, Val_none);
    } else {
      gboolean val = garrow_boolean_array_get_value(bool_array, i);
      v_some = caml_alloc(1, 0); /* Some(...) */
      Store_field(v_some, 0, Val_bool(val));
      Store_field(v_result, i, v_some);
    }
  }

  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read a String column into an OCaml string option array.
   Unrefs the GArrowArray after copying all data. */
CAMLprim value caml_arrow_read_string_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal2(v_result, v_some);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  gint64 length = garrow_array_get_length(array);

  v_result = caml_alloc(length, 0);

  GArrowStringArray *str_array = GARROW_IS_STRING_ARRAY(array) ? GARROW_STRING_ARRAY(array) : NULL;
  GArrowLargeStringArray *lstr_array = GARROW_IS_LARGE_STRING_ARRAY(array) ? GARROW_LARGE_STRING_ARRAY(array) : NULL;

  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i)) {
      Store_field(v_result, i, Val_none);
    } else {
      gchar *val = NULL;
      if (str_array) val = garrow_string_array_get_string(str_array, i);
      else if (lstr_array) val = garrow_large_string_array_get_string(lstr_array, i);

      if (val) {
        v_some = caml_alloc(1, 0); /* Some(...) */
        Store_field(v_some, 0, caml_copy_string(val));
        g_free(val);
        Store_field(v_result, i, v_some);
      } else {
        Store_field(v_result, i, Val_none);
      }
    }
  }

  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read a Date32 (or Date64) column into an OCaml int option array.
   Date32 stores days since epoch (1970-01-01).
   Date64 stores milliseconds since epoch, which we convert to days.
   Unrefs the GArrowArray after copying all data. */
CAMLprim value caml_arrow_read_date32_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal2(v_result, v_some);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  gint64 length = garrow_array_get_length(array);

  v_result = caml_alloc(length, 0);

  GArrowDate32Array *date32_array = GARROW_IS_DATE32_ARRAY(array) ? GARROW_DATE32_ARRAY(array) : NULL;
  GArrowDate64Array *date64_array = GARROW_IS_DATE64_ARRAY(array) ? GARROW_DATE64_ARRAY(array) : NULL;

  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i)) {
      Store_field(v_result, i, Val_none);
    } else {
      gint32 days = 0;
      if (date32_array) {
        days = garrow_date32_array_get_value(date32_array, i);
      } else if (date64_array) {
        gint64 millis = garrow_date64_array_get_value(date64_array, i);
        /* Date64 stores midnight-aligned milliseconds; floor to days.
           Arrow spec requires Date64 values to be multiples of 86400000,
           so truncation == floor for well-formed data. */
        days = (gint32)(millis / 86400000LL);
      }
      v_some = caml_alloc(1, 0); /* Some(...) */
      Store_field(v_some, 0, Val_long(days));
      Store_field(v_result, i, v_some);
    }
  }

  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read a Timestamp column into an OCaml int64 option array.
   T stores datetimes as microseconds since the UNIX epoch, so timestamp
   arrays in second/milli/nano units are normalized to microseconds. */
CAMLprim value caml_arrow_read_timestamp_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal2(v_result, v_some);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  gint64 length = garrow_array_get_length(array);

  v_result = caml_alloc(length, 0);

  GArrowTimestampArray *timestamp_array =
    GARROW_IS_TIMESTAMP_ARRAY(array) ? GARROW_TIMESTAMP_ARRAY(array) : NULL;
  GArrowDataType *dtype = garrow_array_get_value_data_type(array);
  GArrowTimeUnit unit = GARROW_TIME_UNIT_MICRO;
  if (dtype != NULL && GARROW_IS_TIMESTAMP_DATA_TYPE(dtype)) {
    unit = garrow_timestamp_data_type_get_unit(GARROW_TIMESTAMP_DATA_TYPE(dtype));
  }

  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i) || timestamp_array == NULL) {
      Store_field(v_result, i, Val_none);
    } else {
      gint64 raw = garrow_timestamp_array_get_value(timestamp_array, i);
      gint64 micros = raw;
      switch (unit) {
        case GARROW_TIME_UNIT_SECOND:
          micros = raw * 1000000LL;
          break;
        case GARROW_TIME_UNIT_MILLI:
          micros = raw * 1000LL;
          break;
        case GARROW_TIME_UNIT_MICRO:
          micros = raw;
          break;
        case GARROW_TIME_UNIT_NANO:
          micros = raw / 1000LL;
          if (raw < 0 && (raw % 1000LL) != 0) {
            micros -= 1;
          }
          break;
        default:
          micros = raw;
          break;
      }
      v_some = caml_alloc(1, 0); /* Some(...) */
      Store_field(v_some, 0, caml_copy_int64(micros));
      Store_field(v_result, i, v_some);
    }
  }

  if (dtype != NULL) {
    g_object_unref(dtype);
  }
  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read a Dictionary (factor) column into an OCaml tuple:
   (int option array * string list * bool)
   - indices: 0-based index into levels for each row (None for NA)
   - levels: list of unique level strings
   - ordered: read from GArrowDictionaryDataType's ordered property
   Unrefs the GArrowArray after copying all data. */
CAMLprim value caml_arrow_read_dictionary_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal5(v_result, v_indices, v_some, v_levels, v_cons);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);

  if (!GARROW_IS_DICTIONARY_ARRAY(array)) {
    /* Not a dictionary array — return empty result */
    v_indices = caml_alloc(0, 0);
    v_levels = Val_emptylist;
    v_result = caml_alloc(3, 0);
    Store_field(v_result, 0, v_indices);
    Store_field(v_result, 1, v_levels);
    Store_field(v_result, 2, Val_bool(0));
    g_object_unref(array);
    CAMLreturn(v_result);
  }

  GArrowDictionaryArray *dict_array = GARROW_DICTIONARY_ARRAY(array);
  gint64 length = garrow_array_get_length(array);

  /* Read ordered flag from the Arrow dictionary data type */
  GArrowDataType *arr_dtype = garrow_array_get_value_data_type(array);
  gboolean ordered = FALSE;
  if (GARROW_IS_DICTIONARY_DATA_TYPE(arr_dtype)) {
    ordered = garrow_dictionary_data_type_is_ordered(
      GARROW_DICTIONARY_DATA_TYPE(arr_dtype));
  }
  g_object_unref(arr_dtype);

  /* Extract dictionary (levels) — only string dictionaries are supported */
  GArrowArray *dictionary = garrow_dictionary_array_get_dictionary(dict_array);
  gint64 n_levels = garrow_array_get_length(dictionary);

  if (!GARROW_IS_STRING_ARRAY(dictionary) && !GARROW_IS_LARGE_STRING_ARRAY(dictionary)) {
    /* Non-string dictionary values are not supported for factor columns.
       Return empty result (NullColumn equivalent) rather than partial data. */
    v_indices = caml_alloc(0, 0);
    v_levels = Val_emptylist;
    v_result = caml_alloc(3, 0);
    Store_field(v_result, 0, v_indices);
    Store_field(v_result, 1, v_levels);
    Store_field(v_result, 2, Val_bool(0));
    g_object_unref(dictionary);
    g_object_unref(array);
    CAMLreturn(v_result);
  }

  /* Build OCaml string list for levels (in order) */
  v_levels = Val_emptylist;
  for (gint64 i = n_levels - 1; i >= 0; i--) {
    gchar *level_str = NULL;
    if (GARROW_IS_STRING_ARRAY(dictionary)) {
      level_str = garrow_string_array_get_string(GARROW_STRING_ARRAY(dictionary), i);
    } else {
      level_str = garrow_large_string_array_get_string(GARROW_LARGE_STRING_ARRAY(dictionary), i);
    }
    if (level_str) {
      v_cons = caml_alloc(2, 0);
      Store_field(v_cons, 0, caml_copy_string(level_str));
      Store_field(v_cons, 1, v_levels);
      v_levels = v_cons;
      g_free(level_str);
    }
  }

  /* Extract indices */
  GArrowArray *indices_arr = garrow_dictionary_array_get_indices(dict_array);
  v_indices = caml_alloc(length, 0);

  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i)) {
      Store_field(v_indices, i, Val_none);
    } else {
      gint64 idx = 0;
      if (GARROW_IS_INT8_ARRAY(indices_arr))
        idx = garrow_int8_array_get_value(GARROW_INT8_ARRAY(indices_arr), i);
      else if (GARROW_IS_INT16_ARRAY(indices_arr))
        idx = garrow_int16_array_get_value(GARROW_INT16_ARRAY(indices_arr), i);
      else if (GARROW_IS_INT32_ARRAY(indices_arr))
        idx = garrow_int32_array_get_value(GARROW_INT32_ARRAY(indices_arr), i);
      else if (GARROW_IS_INT64_ARRAY(indices_arr))
        idx = garrow_int64_array_get_value(GARROW_INT64_ARRAY(indices_arr), i);
      else if (GARROW_IS_UINT8_ARRAY(indices_arr))
        idx = (gint64)garrow_uint8_array_get_value(GARROW_UINT8_ARRAY(indices_arr), i);
      else if (GARROW_IS_UINT16_ARRAY(indices_arr))
        idx = (gint64)garrow_uint16_array_get_value(GARROW_UINT16_ARRAY(indices_arr), i);
      else if (GARROW_IS_UINT32_ARRAY(indices_arr))
        idx = (gint64)garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(indices_arr), i);
      else if (GARROW_IS_UINT64_ARRAY(indices_arr))
        idx = (gint64)garrow_uint64_array_get_value(GARROW_UINT64_ARRAY(indices_arr), i);
      else {
        /* Unsupported index type — treat as null */
        Store_field(v_indices, i, Val_none);
        continue;
      }

      v_some = caml_alloc(1, 0); /* Some(...) */
      Store_field(v_some, 0, Val_long(idx));
      Store_field(v_indices, i, v_some);
    }
  }

  /* dictionary and indices_arr are transfer-full wrappers (owned by us):
     unref both before returning. */
  g_object_unref(dictionary);
  g_object_unref(indices_arr);

  /* Build result tuple: (indices, levels, ordered) */
  v_result = caml_alloc(3, 0);
  Store_field(v_result, 0, v_indices);
  Store_field(v_result, 1, v_levels);
  Store_field(v_result, 2, Val_bool(ordered));

  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read a List column into an OCaml array of (int * int) option.
   Each element is Some(offset, length) describing a slice of the child array,
   or None for null entries. The child array nativeint is returned separately
   so the OCaml side can read it with the appropriate typed reader.
   Returns: (nativeint option * (int * int) option array)
     - nativeint option: child GArrowArray pointer (Some) or None if empty
     - (int * int) option array: per-row (offset, length) or None for null */
CAMLprim value caml_arrow_read_list_column(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal5(v_result, v_slices, v_some, v_tuple, v_child_opt);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);

  if (!GARROW_IS_LIST_ARRAY(array)) {
    /* Not a list array — return (None, [||]) */
    v_slices = caml_alloc(0, 0);
    v_result = caml_alloc(2, 0);
    Store_field(v_result, 0, Val_none);
    Store_field(v_result, 1, v_slices);
    g_object_unref(array);
    CAMLreturn(v_result);
  }

  GArrowListArray *list_array = GARROW_LIST_ARRAY(array);
  gint64 length = garrow_array_get_length(array);

  /* Get the flattened child values array.
     garrow_list_array_get_values() returns a borrowed reference (transfer none),
     so we must take our own reference to keep it alive after unreffing the
     parent list array below. The OCaml side will release this reference via
     arrow_unref after reading all struct fields. */
  GArrowArray *values_array = garrow_list_array_get_values(list_array);
  g_object_ref(values_array);

  /* Wrap child array pointer as Some(nativeint) */
  v_child_opt = caml_alloc(1, 0); /* Some(...) */
  Store_field(v_child_opt, 0, caml_copy_nativeint((intnat)values_array));

  /* Build per-row slice descriptors */
  v_slices = caml_alloc(length, 0);
  for (gint64 i = 0; i < length; i++) {
    if (garrow_array_is_null(array, i)) {
      Store_field(v_slices, i, Val_none);
    } else {
      gint64 offset = (gint64)garrow_list_array_get_value_offset(list_array, i);
      gint64 len = (gint64)garrow_list_array_get_value_length(list_array, i);
      v_tuple = caml_alloc(2, 0);
      Store_field(v_tuple, 0, Val_int(offset));
      Store_field(v_tuple, 1, Val_int(len));
      v_some = caml_alloc(1, 0); /* Some(...) */
      Store_field(v_some, 0, v_tuple);
      Store_field(v_slices, i, v_some);
    }
  }

  v_result = caml_alloc(2, 0);
  Store_field(v_result, 0, v_child_opt);
  Store_field(v_result, 1, v_slices);

  g_object_unref(array);
  CAMLreturn(v_result);
}

/* Read the schema (field names + type tags + timestamp timezones) from a struct array.
   Returns OCaml list of (string * int * string option) triples.
   Does NOT take ownership of the input array — caller manages lifecycle. */
CAMLprim value caml_arrow_read_struct_fields(value v_ptr) {
  CAMLparam1(v_ptr);
  CAMLlocal4(v_result, v_tuple, v_cons, v_tz);

  GArrowArray *arr = (GArrowArray *)Nativeint_val(v_ptr);

  if (!GARROW_IS_STRUCT_ARRAY(arr)) {
    CAMLreturn(Val_emptylist);
  }

  GArrowDataType *base_dtype = garrow_array_get_value_data_type(arr);
  if (!GARROW_IS_STRUCT_DATA_TYPE(base_dtype)) {
    g_object_unref(base_dtype);
    CAMLreturn(Val_emptylist);
  }
  GArrowStructDataType *sdtype = GARROW_STRUCT_DATA_TYPE(base_dtype);
  int n = garrow_struct_data_type_get_n_fields(sdtype);

  v_result = Val_emptylist;
  for (int i = n - 1; i >= 0; i--) {
    GArrowField *field = garrow_struct_data_type_get_field(sdtype, i);
    const gchar *fname = garrow_field_get_name(field);
    GArrowDataType *fdtype = garrow_field_get_data_type(field);

    int type_tag;
    v_tz = Val_none;
    if (GARROW_IS_INT8_DATA_TYPE(fdtype) || GARROW_IS_INT16_DATA_TYPE(fdtype) ||
        GARROW_IS_INT32_DATA_TYPE(fdtype) || GARROW_IS_INT64_DATA_TYPE(fdtype) ||
        GARROW_IS_UINT8_DATA_TYPE(fdtype) || GARROW_IS_UINT16_DATA_TYPE(fdtype) ||
        GARROW_IS_UINT32_DATA_TYPE(fdtype) || GARROW_IS_UINT64_DATA_TYPE(fdtype))
                                                   type_tag = 0;
    else if (GARROW_IS_DOUBLE_DATA_TYPE(fdtype))   type_tag = 1;
    else if (GARROW_IS_BOOLEAN_DATA_TYPE(fdtype))  type_tag = 2;
    else if (GARROW_IS_STRING_DATA_TYPE(fdtype) ||
             GARROW_IS_LARGE_STRING_DATA_TYPE(fdtype))
                                                   type_tag = 3;
    else if (GARROW_IS_DICTIONARY_DATA_TYPE(fdtype))
                                                   type_tag = 4;
    else if (GARROW_IS_LIST_DATA_TYPE(fdtype))     type_tag = 5;
    else if (GARROW_IS_DATE32_DATA_TYPE(fdtype) ||
             GARROW_IS_DATE64_DATA_TYPE(fdtype))   type_tag = 7;
    else if (GARROW_IS_TIMESTAMP_DATA_TYPE(fdtype)) {
                                                   type_tag = 8;
      gchar *tz_identifier = extract_arrow_timezone_identifier(fdtype);
      if (tz_identifier != NULL) {
        v_tz = caml_alloc(1, 0);
        Store_field(v_tz, 0, caml_copy_string(tz_identifier));
        g_free(tz_identifier);
      }
    }
    else                                           type_tag = 6;

    v_tuple = caml_alloc(3, 0);
    Store_field(v_tuple, 0, caml_copy_string(fname));
    Store_field(v_tuple, 1, Val_int(type_tag));
    Store_field(v_tuple, 2, v_tz);

    v_cons = caml_alloc(2, 0);
    Store_field(v_cons, 0, v_tuple);
    Store_field(v_cons, 1, v_result);
    v_result = v_cons;

    /* field and fdtype are transfer-none; do not unref */
  }

  g_object_unref(base_dtype);
  CAMLreturn(v_result);
}

/* Extract a single field (by index) from a struct array.
   Returns Some(nativeint) with the field array pointer, or None.
   The returned array is a new GObject reference that the caller must unref
   (or pass to a column reader which unrefs). */
CAMLprim value caml_arrow_read_struct_field(value v_ptr, value v_idx) {
  CAMLparam2(v_ptr, v_idx);
  CAMLlocal1(v_result);

  GArrowArray *arr = (GArrowArray *)Nativeint_val(v_ptr);
  int idx = Int_val(v_idx);

  if (!GARROW_IS_STRUCT_ARRAY(arr)) {
    CAMLreturn(Val_none);
  }

  GArrowStructArray *sarr = GARROW_STRUCT_ARRAY(arr);
  GArrowArray *field_arr = garrow_struct_array_get_field(sarr, idx);
  if (field_arr == NULL) {
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)field_arr));
  CAMLreturn(v_result);
}

/* Generic GObject unref — used to free child array pointers after reading. */
CAMLprim value caml_arrow_unref(value v_ptr) {
  CAMLparam1(v_ptr);
  gpointer obj = (gpointer)Nativeint_val(v_ptr);
  if (obj) g_object_unref(obj);
  CAMLreturn(Val_unit);
}

/* ===================================================================== */
/* CSV Reading                                                           */
/* ===================================================================== */

/* Read CSV file using Arrow CSV reader */
CAMLprim value caml_arrow_read_csv(value v_path) {
  CAMLparam1(v_path);
  CAMLlocal1(v_result);

  const char *path = String_val(v_path);
  GError *error = NULL;

  /* Open input file */
  GArrowMemoryMappedInputStream *input =
    garrow_memory_mapped_input_stream_new(path, &error);
  if (input == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  /* Create CSV read options with custom NULL values (NA, na, N/A, "") */
  GArrowCSVReadOptions *options = garrow_csv_read_options_new();
  if (options) {
    const gchar *null_values[] = {"NA", "na", "N/A", ""};
    garrow_csv_read_options_set_null_values(options, null_values, 4);
    g_object_set(options, "allow-null-strings", TRUE, NULL);
  }

  /* Create CSV reader */
  GArrowCSVReader *reader =
    garrow_csv_reader_new(GARROW_INPUT_STREAM(input), options, &error);
  if (options) g_object_unref(options);

  if (reader == NULL) {
    g_object_unref(input);
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  /* Read table */
  GArrowTable *table = garrow_csv_reader_read(reader, &error);
  g_object_unref(reader);
  g_object_unref(input);

  if (table == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  /* Wrap as Some(nativeint) */
  v_result = caml_alloc(1, 0);  /* Some(...) */
  Store_field(v_result, 0, caml_copy_nativeint((intnat)table));
  CAMLreturn(v_result);
}

/* Read Parquet file using parquet-glib Arrow reader */
CAMLprim value caml_arrow_read_parquet(value v_path) {
  CAMLparam1(v_path);
  CAMLlocal1(v_result);

  const char *path = String_val(v_path);
  GError *error = NULL;

  GParquetArrowFileReader *reader =
    gparquet_arrow_file_reader_new_path(path, &error);
  if (reader == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowTable *table = gparquet_arrow_file_reader_read_table(reader, &error);
  g_object_unref(reader);

  if (table == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);  /* Some(...) */
  Store_field(v_result, 0, caml_copy_nativeint((intnat)table));
  CAMLreturn(v_result);
}

/* ===================================================================== */
/* Column Projection (Select)                                            */
/* ===================================================================== */

/* Project columns by name — zero-copy operation */
CAMLprim value caml_arrow_table_project(value v_ptr, value v_names) {
  CAMLparam2(v_ptr, v_names);
  CAMLlocal2(v_result, v_head);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);

  /* Count column names */
  int n_names = 0;
  value iter = v_names;
  while (iter != Val_emptylist) {
    n_names++;
    iter = Field(iter, 1);
  }

  /* Build index array from column names */
  guint *indices = (guint *)malloc(sizeof(guint) * n_names);
  GArrowSchema *schema = garrow_table_get_schema(table);

  iter = v_names;
  for (int i = 0; i < n_names; i++) {
    v_head = Field(iter, 0);
    const char *name = String_val(v_head);
    int idx = garrow_schema_get_field_index(schema, name);
    if (idx < 0) {
      free(indices);
      g_object_unref(schema);
      CAMLreturn(Val_none);
    }
    indices[i] = (guint)idx;
    iter = Field(iter, 1);
  }

  /* Build new table with selected columns using Arrow APIs */
  GError *error = NULL;
  GList *fields_list = NULL;
  GArrowChunkedArray **columns_arr = (GArrowChunkedArray **)malloc(sizeof(GArrowChunkedArray *) * n_names);

  for (int i = 0; i < n_names; i++) {
    guint idx = indices[i];
    GArrowField *field = garrow_schema_get_field(schema, idx);
    fields_list = g_list_append(fields_list, g_object_ref(field));
    columns_arr[i] = garrow_table_get_column_data(table, idx);
    g_object_unref(field);
  }
  g_object_unref(schema);
  free(indices);

  GArrowSchema *new_schema = garrow_schema_new(fields_list);
  g_list_free_full(fields_list, g_object_unref);

  GArrowTable *result = garrow_table_new_chunked_arrays(new_schema, columns_arr, n_names, &error);

  for (int i = 0; i < n_names; i++) {
    if (columns_arr[i]) g_object_unref(columns_arr[i]);
  }
  free(columns_arr);
  g_object_unref(new_schema);

  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* ===================================================================== */
/* Filter (Take with boolean mask)                                       */
/* ===================================================================== */

/* Filter rows using a boolean array */
CAMLprim value caml_arrow_table_filter_mask(value v_ptr, value v_mask) {
  CAMLparam2(v_ptr, v_mask);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  if (!Is_block(v_mask)) {
    CAMLreturn(Val_none);
  }
  int n = Wosize_val(v_mask);

  /* Build boolean array from OCaml bool array */
  GArrowBooleanArrayBuilder *builder = garrow_boolean_array_builder_new();
  GError *error = NULL;

  for (int i = 0; i < n; i++) {
    gboolean mask_val = Bool_val(Field(v_mask, i));
    garrow_boolean_array_builder_append_value(builder, mask_val, &error);
    if (error) {
      g_object_unref(builder);
      g_error_free(error);
      CAMLreturn(Val_none);
    }
  }

  GArrowArray *mask_array = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
  g_object_unref(builder);

  if (mask_array == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  /* Apply filter - cast to GArrowBooleanArray as required by the API */
  GArrowTable *result = garrow_table_filter(table, GARROW_BOOLEAN_ARRAY(mask_array), NULL, &error);
  g_object_unref(mask_array);

  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Slice a table: offset, length.
   Returns Some(new_table_ptr) or None. */
CAMLprim value caml_arrow_table_slice(value v_ptr, value v_offset, value v_len) {
  CAMLparam3(v_ptr, v_offset, v_len);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  gint64 offset = Int64_val(v_offset);
  gint64 len = Int64_val(v_len);

  GArrowTable *result = garrow_table_slice(table, offset, len);
  if (result == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Take rows from a table by indices. 
   indices is an OCaml int array.
   Returns Some(new_table_ptr) or None. */
CAMLprim value caml_arrow_table_take(value v_ptr, value v_indices) {
  CAMLparam2(v_ptr, v_indices);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  int n = Wosize_val(v_indices);

  GArrowInt64ArrayBuilder *builder = garrow_int64_array_builder_new();
  GError *error = NULL;

  for (int i = 0; i < n; i++) {
    gint64 idx = Long_val(Field(v_indices, i));
    garrow_int64_array_builder_append_value(builder, idx, &error);
    if (error) {
      g_object_unref(builder);
      g_error_free(error);
      CAMLreturn(Val_none);
    }
  }

  GArrowArray *indices_array = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
  g_object_unref(builder);

  if (indices_array == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowTable *result = garrow_table_take(table, indices_array, NULL, &error);
  g_object_unref(indices_array);

  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

CAMLprim value caml_arrow_table_merge_horizontal(value v_t1, value v_t2) {
  CAMLparam2(v_t1, v_t2);
  GArrowTable *t1 = (GArrowTable *)Nativeint_val(v_t1);
  GArrowTable *t2 = (GArrowTable *)Nativeint_val(v_t2);
  if (!t1 || !t2) CAMLreturn(Val_none);
  GArrowSchema *s2 = garrow_table_get_schema(t2);
  guint n2 = garrow_table_get_n_columns(t2);
  GArrowTable *curr = g_object_ref(t1);
  for (guint i = 0; i < n2; i++) {
    GArrowField *f = garrow_schema_get_field(s2, i);
    GArrowChunkedArray *c = garrow_table_get_column_data(t2, i);
    GError *e = NULL;
    GArrowTable *nxt = garrow_table_add_column(curr, garrow_table_get_n_columns(curr), f, c, &e);
    g_object_unref(f); g_object_unref(c); g_object_unref(curr);
    if (!nxt) { if (e) g_error_free(e); g_object_unref(s2); CAMLreturn(Val_none); }
    curr = nxt;
  }
  g_object_unref(s2);
  CAMLlocal1(v_r); v_r = caml_alloc(1, 0);
  Store_field(v_r, 0, caml_copy_nativeint((intnat)curr));
  CAMLreturn(v_r);
}

/* ===================================================================== */
/* Sort                                                                  */
/* ===================================================================== */

/* Sort table by column name, ascending or descending.
   Returns Some(nativeint) or None on error. */
CAMLprim value caml_arrow_table_sort(value v_ptr, value v_col_name, value v_ascending) {
  CAMLparam3(v_ptr, v_col_name, v_ascending);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);
  gboolean ascending = Bool_val(v_ascending);

  GError *error = NULL;

  /* Create sort key with column name and order */
  GArrowSortOrder order = ascending
    ? GARROW_SORT_ORDER_ASCENDING
    : GARROW_SORT_ORDER_DESCENDING;
  GArrowSortKey *sort_key = garrow_sort_key_new(col_name, order, &error);
  if (sort_key == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowSortOptions *options = garrow_sort_options_new(NULL);
  garrow_sort_options_add_sort_key(options, sort_key);

  /* Get sort indices */
  GArrowUInt64Array *indices =
    garrow_table_sort_indices(table, options, &error);
  g_object_unref(sort_key);
  g_object_unref(options);

  if (indices == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  /* Take rows by sorted indices */
  GArrowTable *sorted = garrow_table_take(table,
    GARROW_ARRAY(indices), NULL, &error);
  g_object_unref(indices);

  if (sorted == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)sorted));
  CAMLreturn(v_result);
}

/* Remove a column by name.
   Returns Some(new_table_ptr) or None. */
CAMLprim value caml_arrow_table_remove_column(value v_ptr, value v_name) {
  CAMLparam2(v_ptr, v_name);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *name = String_val(v_name);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, name);
  g_object_unref(schema);

  if (idx < 0) CAMLreturn(Val_none);

  GError *error = NULL;
  GArrowTable *result = garrow_table_remove_column(table, idx, &error);
  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Rename a column: old_name, new_name.
   Returns Some(new_table_ptr) or None. */
CAMLprim value caml_arrow_table_rename_column(value v_ptr, value v_old, value v_new) {
  CAMLparam3(v_ptr, v_old, v_new);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *old_name = String_val(v_old);
  const char *new_name = String_val(v_new);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, old_name);
  if (idx < 0) {
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GArrowField *old_field = garrow_schema_get_field(schema, idx);
  GArrowDataType *dtype = garrow_field_get_data_type(old_field);
  GArrowField *new_field = garrow_field_new(new_name, dtype);
  GArrowChunkedArray *ca = garrow_table_get_column_data(table, idx);

  /* dtype from garrow_field_get_data_type is transfer-none; do not unref. */
  g_object_unref(old_field);
  g_object_unref(schema);

  GError *error = NULL;
  GArrowTable *tmp = garrow_table_remove_column(table, idx, &error);
  if (tmp == NULL) {
    g_object_unref(ca); g_object_unref(new_field);
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowTable *result = garrow_table_add_column(tmp, idx, new_field, ca, &error);
  g_object_unref(tmp);
  g_object_unref(ca);
  g_object_unref(new_field);

  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Add a column from another table: dst_table, new_name, src_table, src_col_name.
   Returns Some(new_table_ptr) or None. */
CAMLprim value caml_arrow_table_add_column_from_table(value v_dst, value v_name, value v_src, value v_src_name) {
  CAMLparam4(v_dst, v_name, v_src, v_src_name);
  CAMLlocal1(v_result);

  GArrowTable *dst = (GArrowTable *)Nativeint_val(v_dst);
  GArrowTable *src = (GArrowTable *)Nativeint_val(v_src);
  const char *name = String_val(v_name);
  const char *src_name = String_val(v_src_name);

  GArrowSchema *src_schema = garrow_table_get_schema(src);
  gint src_idx = garrow_schema_get_field_index(src_schema, src_name);
  if (src_idx < 0) {
    g_object_unref(src_schema);
    CAMLreturn(Val_none);
  }

  GArrowField *src_field = garrow_schema_get_field(src_schema, src_idx);
  GArrowDataType *dtype = garrow_field_get_data_type(src_field);
  GArrowField *new_field = garrow_field_new(name, dtype);
  GArrowChunkedArray *ca = garrow_table_get_column_data(src, src_idx);

  /* dtype from garrow_field_get_data_type is transfer-none; do not unref. */
  g_object_unref(src_field);
  g_object_unref(src_schema);

  GError *error = NULL;
  guint n_columns = garrow_table_get_n_columns(dst);
  
  GArrowSchema *dst_schema = garrow_table_get_schema(dst);
  gint dst_idx = garrow_schema_get_field_index(dst_schema, name);
  g_object_unref(dst_schema);

  GArrowTable *result;
  if (dst_idx >= 0) {
    GArrowTable *tmp = garrow_table_remove_column(dst, dst_idx, &error);
    if (tmp == NULL) {
      g_object_unref(ca); g_object_unref(new_field);
      if (error) g_error_free(error);
      CAMLreturn(Val_none);
    }
    result = garrow_table_add_column(tmp, dst_idx, new_field, ca, &error);
    g_object_unref(tmp);
  } else {
    result = garrow_table_add_column(dst, n_columns, new_field, ca, &error);
  }

  g_object_unref(ca);
  g_object_unref(new_field);

  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* ===================================================================== */
/* Scalar Arithmetic Operations                                          */
/* ===================================================================== */

/* Helper: rebuild a GArrowTable replacing one column's ChunkedArray.
   Copies the schema and all columns, substituting the column at `idx`
   with `new_col`. The schema field at `idx` is updated to match the
   new column's data type (e.g., Int64 → Float64 after scalar op).
   Returns a new GArrowTable* or NULL on failure. */
static GArrowTable *
rebuild_table_with_column(GArrowTable *table, guint idx, GArrowChunkedArray *new_col)
{
  GError *error = NULL;
  GArrowSchema *old_schema = garrow_table_get_schema(table);
  guint ncols = garrow_schema_n_fields(old_schema);

  GList *fields_list = NULL;
  GArrowChunkedArray **columns_arr =
      (GArrowChunkedArray **)malloc(sizeof(GArrowChunkedArray *) * ncols);

  for (guint i = 0; i < ncols; i++) {
    if (i == idx) {
      /* Create a new field with the replacement column's data type */
      GArrowField *old_field = garrow_schema_get_field(old_schema, i);
      const gchar *name = garrow_field_get_name(old_field);
      GArrowDataType *new_dtype = garrow_chunked_array_get_value_data_type(new_col);
      GArrowField *new_field = garrow_field_new(name, new_dtype);
      fields_list = g_list_append(fields_list, new_field);
      columns_arr[i] = g_object_ref(new_col);
      g_object_unref(new_dtype);
      g_object_unref(old_field);
    } else {
      GArrowField *field = garrow_schema_get_field(old_schema, i);
      fields_list = g_list_append(fields_list, g_object_ref(field));
      columns_arr[i] = garrow_table_get_column_data(table, i);
      g_object_unref(field);
    }
  }

  GArrowSchema *new_schema = garrow_schema_new(fields_list);
  g_list_free_full(fields_list, g_object_unref);

  GArrowTable *result =
      garrow_table_new_chunked_arrays(new_schema, columns_arr, ncols, &error);

  for (guint i = 0; i < ncols; i++) {
    if (columns_arr[i]) g_object_unref(columns_arr[i]);
  }
  free(columns_arr);
  g_object_unref(new_schema);
  g_object_unref(old_schema);

  if (result == NULL && error) g_error_free(error);
  return result;
}

/* Helper: apply a scalar arithmetic operation element-by-element on a
   Float64 (double) column. Builds a new GArrowChunkedArray* with the
   results. op_code: 0=add, 1=multiply, 2=subtract, 3=divide.
   Returns NULL on failure or type mismatch. */
static GArrowChunkedArray *
apply_double_scalar_op(GArrowChunkedArray *chunked, double scalar_val, int op_code)
{
  const char *func_name = NULL;
  switch (op_code) {
    case 0: func_name = "add"; break;
    case 1: func_name = "multiply"; break;
    case 2: func_name = "subtract"; break;
    case 3: func_name = "divide"; break;
    default: return NULL;
  }

  GArrowFunction *func = garrow_function_find(func_name);
  if (!func) return NULL;

  GArrowChunkedArrayDatum *datum1 = garrow_chunked_array_datum_new(chunked);
  GArrowDoubleScalar *scalar = garrow_double_scalar_new(scalar_val);
  GArrowScalarDatum *datum2 = garrow_scalar_datum_new(GARROW_SCALAR(scalar));

  GList *args = NULL;
  args = g_list_append(args, datum1);
  args = g_list_append(args, datum2);

  GError *error = NULL;
  GArrowDatum *result_datum = garrow_function_execute(func, args, NULL, NULL, &error);

  g_list_free(args);
  g_object_unref(datum1);
  g_object_unref(datum2);
  g_object_unref(scalar);

  if (error) {
    if (result_datum) g_object_unref(result_datum);
    g_error_free(error);
    return NULL;
  }

  GArrowChunkedArray *result = NULL;
  if (result_datum) {
    if (GARROW_IS_CHUNKED_ARRAY_DATUM(result_datum)) {
      g_object_get(result_datum, "value", &result, NULL);
    }
    g_object_unref(result_datum);
  }

  return result;
}

/* Generic scalar operation: table_ptr, column_name, scalar, op_code.
   op_code: 0=add, 1=multiply, 2=subtract, 3=divide.
   Returns Some(new_table_ptr) or None. */
static value arrow_scalar_op_impl(value v_ptr, value v_col_name, value v_scalar, int op_code) {
  CAMLparam3(v_ptr, v_col_name, v_scalar);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);
  double scalar_val = Double_val(v_scalar);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *col = garrow_table_get_column_data(table, idx);
  if (col == NULL) CAMLreturn(Val_none);

  GArrowChunkedArray *result_col = apply_double_scalar_op(col, scalar_val, op_code);
  g_object_unref(col);

  if (result_col == NULL) CAMLreturn(Val_none);

  GArrowTable *new_table = rebuild_table_with_column(table, (guint)idx, result_col);
  g_object_unref(result_col);

  if (new_table == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)new_table));
  CAMLreturn(v_result);
}

/* Add a scalar to every element of a column.
   Args: table_ptr, column_name, scalar_value
   Returns: Some(new_table_ptr) or None */
CAMLprim value caml_arrow_compute_add_scalar(value v_ptr, value v_col_name, value v_scalar) {
  return arrow_scalar_op_impl(v_ptr, v_col_name, v_scalar, 0);
}

/* Multiply every element of a column by a scalar.
   Args: table_ptr, column_name, scalar_value
   Returns: Some(new_table_ptr) or None */
CAMLprim value caml_arrow_compute_multiply_scalar(value v_ptr, value v_col_name, value v_scalar) {
  return arrow_scalar_op_impl(v_ptr, v_col_name, v_scalar, 1);
}

/* Subtract a scalar from every element of a column.
   Args: table_ptr, column_name, scalar_value
   Returns: Some(new_table_ptr) or None */
CAMLprim value caml_arrow_compute_subtract_scalar(value v_ptr, value v_col_name, value v_scalar) {
  return arrow_scalar_op_impl(v_ptr, v_col_name, v_scalar, 2);
}

/* Divide every element of a column by a scalar.
   Args: table_ptr, column_name, scalar_value
   Returns: Some(new_table_ptr) or None */
CAMLprim value caml_arrow_compute_divide_scalar(value v_ptr, value v_col_name, value v_scalar) {
  return arrow_scalar_op_impl(v_ptr, v_col_name, v_scalar, 3);
}

/* ===================================================================== */
/* Column-to-Column Arithmetic (Vectorized Processing)                    */
/* ===================================================================== */

/* Helper: apply a binary arithmetic operation element-by-element between two
   numeric columns. Builds a new GArrowChunkedArray* with the results.
   op_code: 0=add, 1=multiply, 2=subtract, 3=divide.
   Returns NULL on failure or type mismatch. */
static GArrowChunkedArray *
apply_double_column_op(GArrowChunkedArray *chunked1, GArrowChunkedArray *chunked2,
                       gint64 nrows, int op_code)
{
  const char *func_name = NULL;
  switch (op_code) {
    case 0: func_name = "add"; break;
    case 1: func_name = "multiply"; break;
    case 2: func_name = "subtract"; break;
    case 3: func_name = "divide"; break;
    default: return NULL;
  }

  GArrowFunction *func = garrow_function_find(func_name);
  if (!func) return NULL;

  GArrowChunkedArrayDatum *datum1 = garrow_chunked_array_datum_new(chunked1);
  GArrowChunkedArrayDatum *datum2 = garrow_chunked_array_datum_new(chunked2);

  GList *args = NULL;
  args = g_list_append(args, datum1);
  args = g_list_append(args, datum2);

  GError *error = NULL;
  GArrowDatum *result_datum = garrow_function_execute(func, args, NULL, NULL, &error);

  g_list_free(args);
  g_object_unref(datum1);
  g_object_unref(datum2);

  if (error) {
    if (result_datum) g_object_unref(result_datum);
    g_error_free(error);
    return NULL;
  }

  GArrowChunkedArray *result = NULL;
  if (result_datum) {
    if (GARROW_IS_CHUNKED_ARRAY_DATUM(result_datum)) {
      g_object_get(result_datum, "value", &result, NULL);
    }
    g_object_unref(result_datum);
  }

  return result;
}

/* Implementation for column-to-column binary operations.
   Looks up two columns by name, applies the operation, and builds a new table
   with a result column appended (named after the first column).
   Args: table_ptr, col_name1, col_name2, result_col_name
   Returns: Some(new_table_ptr) or None */
static value arrow_column_op_impl(value v_ptr, value v_col1, value v_col2,
                                  value v_result_name, int op_code) {
  CAMLparam4(v_ptr, v_col1, v_col2, v_result_name);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col1_name = String_val(v_col1);
  const char *col2_name = String_val(v_col2);
  const char *result_name = String_val(v_result_name);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx1 = garrow_schema_get_field_index(schema, col1_name);
  gint idx2 = garrow_schema_get_field_index(schema, col2_name);
  g_object_unref(schema);

  if (idx1 < 0 || idx2 < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *ca1 = garrow_table_get_column_data(table, idx1);
  GArrowChunkedArray *ca2 = garrow_table_get_column_data(table, idx2);
  if (ca1 == NULL || ca2 == NULL) {
    if (ca1) g_object_unref(ca1);
    if (ca2) g_object_unref(ca2);
    CAMLreturn(Val_none);
  }

  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowChunkedArray *result_col = apply_double_column_op(ca1, ca2, nrows, op_code);
  g_object_unref(ca1);
  g_object_unref(ca2);

  if (result_col == NULL) CAMLreturn(Val_none);

  /* Add the result column to the table */
  GError *error = NULL;
  GArrowDataType *dtype = garrow_chunked_array_get_value_data_type(result_col);
  GArrowField *field = garrow_field_new(result_name, dtype);
  g_object_unref(dtype);

  guint ncols = garrow_table_get_n_columns(table);
  GArrowTable *new_table =
      garrow_table_add_column(table, ncols, field, result_col, &error);
  g_object_unref(field);
  g_object_unref(result_col);

  if (new_table == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)new_table));
  CAMLreturn(v_result);
}

/* Add two columns element-wise: result[i] = col1[i] + col2[i]
   Args: table_ptr, col1_name, col2_name, result_col_name
   Returns: Some(new_table_ptr) or None */
CAMLprim value caml_arrow_compute_add_columns(value v_ptr, value v_col1,
                                               value v_col2, value v_result) {
  return arrow_column_op_impl(v_ptr, v_col1, v_col2, v_result, 0);
}

/* Multiply two columns element-wise: result[i] = col1[i] * col2[i] */
CAMLprim value caml_arrow_compute_multiply_columns(value v_ptr, value v_col1,
                                                    value v_col2, value v_result) {
  return arrow_column_op_impl(v_ptr, v_col1, v_col2, v_result, 1);
}

/* Subtract two columns element-wise: result[i] = col1[i] - col2[i] */
CAMLprim value caml_arrow_compute_subtract_columns(value v_ptr, value v_col1,
                                                    value v_col2, value v_result) {
  return arrow_column_op_impl(v_ptr, v_col1, v_col2, v_result, 2);
}

/* Divide two columns element-wise: result[i] = col1[i] / col2[i] */
CAMLprim value caml_arrow_compute_divide_columns(value v_ptr, value v_col1,
                                                  value v_col2, value v_result) {
  return arrow_column_op_impl(v_ptr, v_col1, v_col2, v_result, 3);
}

/* ===================================================================== */
/* Group-By & Aggregation (Phase 3)                                      */
/* ===================================================================== */

/* Grouped table structure — stores pre-computed group information.
   Used as an opaque handle passed between OCaml group_by and aggregate calls. */
typedef struct {
  GArrowTable *table;       /* Original table (ref counted) */
  int n_groups;             /* Number of unique groups */
  int n_keys;               /* Number of key columns */
  gint64 **group_row_indices; /* changed from int** */
  int *group_sizes;         /* group_sizes[g] = number of rows in group g */
  gchar ***group_key_values; /* group_key_values[g][k] = string key value for group g, key k */
  gchar **key_names;        /* key_names[k] = name of key column k */
} GroupedTable;

/* Free a GroupedTable and all its resources */
static void grouped_table_free(GroupedTable *gt) {
  if (gt == NULL) return;
  for (int g = 0; g < gt->n_groups; g++) {
    free(gt->group_row_indices[g]);
    for (int k = 0; k < gt->n_keys; k++) {
      g_free(gt->group_key_values[g][k]);
    }
    free(gt->group_key_values[g]);
  }
  free(gt->group_row_indices);
  free(gt->group_sizes);
  free(gt->group_key_values);
  for (int k = 0; k < gt->n_keys; k++) {
    g_free(gt->key_names[k]);
  }
  free(gt->key_names);
  g_object_unref(gt->table);
  free(gt);
}

CAMLprim value caml_arrow_grouped_table_free(value v_ptr) {
  CAMLparam1(v_ptr);
  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_ptr);
  grouped_table_free(gt);
  CAMLreturn(Val_unit);
}

/* Extract pre-computed group indices from a native grouped table.
   Returns (string * int list) list to match OCaml fallback structure. */
CAMLprim value caml_arrow_grouped_table_get_indices(value v_ptr) {
  CAMLparam1(v_ptr);
  CAMLlocal5(v_result, v_group_indices, v_cons, v_tuple, v_key_str);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_ptr);
  if (gt == NULL) {
    CAMLreturn(Val_emptylist);
  }

  v_result = Val_emptylist;
  for (int i = gt->n_groups - 1; i >= 0; i--) {
    /* Build composite key string */
    GString *s = g_string_new("");
    for (int k = 0; k < gt->n_keys; k++) {
      if (k > 0) g_string_append(s, "|");
      if (gt->group_key_values[i][k] != NULL) {
        g_string_append(s, gt->group_key_values[i][k]);
      }
    }
    v_key_str = caml_copy_string(s->str);
    g_string_free(s, TRUE);

    /* Build row indices list */
    v_group_indices = Val_emptylist;
    for (int j = gt->group_sizes[i] - 1; j >= 0; j--) {
      v_cons = caml_alloc(2, 0);
      Store_field(v_cons, 0, Val_int(gt->group_row_indices[i][j]));
      Store_field(v_cons, 1, v_group_indices);
      v_group_indices = v_cons;
    }

    /* Build (key_str, indices_list) tuple and cons onto result */
    v_tuple = caml_alloc(2, 0);
    Store_field(v_tuple, 0, v_key_str);
    Store_field(v_tuple, 1, v_group_indices);

    v_cons = caml_alloc(2, 0);
    Store_field(v_cons, 0, v_tuple);
    Store_field(v_cons, 1, v_result);
    v_result = v_cons;
  }

  CAMLreturn(v_result);
}

/* Native nest: returns a list of (string * nativeint) where nativeint is a GArrowTable*.
   Each GArrowTable* corresponds to one group's subset of the original table. */
CAMLprim value caml_arrow_grouped_table_nest(value v_ptr) {
  CAMLparam1(v_ptr);
  CAMLlocal3(v_result, v_cons, v_tuple);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_ptr);
  if (gt == NULL) {
    CAMLreturn(Val_emptylist);
  }

  GArrowTable *base_table = gt->table;
  v_result = Val_emptylist;

  for (int i = gt->n_groups - 1; i >= 0; i--) {
    /* Build indices array for garrow_table_take */
    GArrowInt64ArrayBuilder *builder = garrow_int64_array_builder_new();
    GError *error = NULL;
    garrow_int64_array_builder_append_values(builder, gt->group_row_indices[i], gt->group_sizes[i], NULL, 0, &error);
    if (error) {
      g_object_unref(builder);
      g_error_free(error);
      continue;
    }
    GArrowArray *indices_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
    g_object_unref(builder);
    if (error) {
      if (indices_arr) g_object_unref(indices_arr);
      g_error_free(error);
      continue;
    }
    if (indices_arr == NULL) {
      continue;
    }

    GArrowTable *sub = garrow_table_take(base_table, indices_arr, NULL, &error);
    g_object_unref(indices_arr);

    if (sub != NULL) {
      /* Build composite key string */
      GString *s = g_string_new("");
      for (int k = 0; k < gt->n_keys; k++) {
        if (k > 0) g_string_append(s, "|");
        if (gt->group_key_values[i][k] != NULL) {
          g_string_append(s, gt->group_key_values[i][k]);
        }
      }

      v_tuple = caml_alloc(2, 0);
      Store_field(v_tuple, 0, caml_copy_string(s->str));
      Store_field(v_tuple, 1, caml_copy_nativeint((intnat)sub));
      g_string_free(s, TRUE);

      v_cons = caml_alloc(2, 0);
      Store_field(v_cons, 0, v_tuple);
      Store_field(v_cons, 1, v_result);
      v_result = v_cons;
    } else if (error) {
      g_error_free(error);
    }
  }

  CAMLreturn(v_result);
}

typedef struct {
  GArrowChunkedArray *chunked;
  guint n_chunks;
  guint chunk_index;
  gint64 chunk_start;
  gint64 chunk_end;
  GArrowArray *chunk;
} NumericChunkCursor;

static void
numeric_chunk_cursor_clear_chunk(NumericChunkCursor *cursor)
{
  if (cursor->chunk != NULL) {
    g_object_unref(cursor->chunk);
    cursor->chunk = NULL;
  }
}

static void
numeric_chunk_cursor_init(NumericChunkCursor *cursor, GArrowChunkedArray *chunked)
{
  cursor->chunked = chunked;
  cursor->n_chunks = garrow_chunked_array_get_n_chunks(chunked);
  cursor->chunk_index = 0;
  cursor->chunk_start = 0;
  cursor->chunk_end = 0;
  cursor->chunk = NULL;
}

static void
numeric_chunk_cursor_reset(NumericChunkCursor *cursor)
{
  numeric_chunk_cursor_clear_chunk(cursor);
  cursor->chunk_index = 0;
  cursor->chunk_start = 0;
  cursor->chunk_end = 0;
}

static void
numeric_chunk_cursor_destroy(NumericChunkCursor *cursor)
{
  numeric_chunk_cursor_clear_chunk(cursor);
}

static gboolean
numeric_chunk_cursor_seek(NumericChunkCursor *cursor, gint64 row_idx, gint64 *offset)
{
  /* Group rows are typically visited in ascending order inside a group, but a
     fresh group can start at an earlier row than the previous group's last row.
     When row_idx < cursor->chunk_start, the backward seek resets the cursor to
     maintain correctness, at the cost of re-scanning chunks from the beginning
     for that group. */
  if (row_idx < cursor->chunk_start) {
    numeric_chunk_cursor_reset(cursor);
  }

  while (cursor->chunk_index < cursor->n_chunks) {
    if (cursor->chunk == NULL) {
      cursor->chunk = garrow_chunked_array_get_chunk(cursor->chunked, cursor->chunk_index);
      if (cursor->chunk == NULL) {
        return FALSE;
      }

      gint64 chunk_len = garrow_array_get_length(cursor->chunk);
      cursor->chunk_end = cursor->chunk_start + chunk_len;
      if (chunk_len <= 0) {
        /* Defensive handling for empty chunks, which can occur in real Arrow
           data after filtering or other operations: advance to the next chunk
           so the cursor cannot get stuck on a zero-length segment. */
        cursor->chunk_start = cursor->chunk_end;
        numeric_chunk_cursor_clear_chunk(cursor);
        cursor->chunk_index++;
        continue;
      }
    }

    if (row_idx < cursor->chunk_end) {
      *offset = row_idx - cursor->chunk_start;
      return TRUE;
    }

    cursor->chunk_start = cursor->chunk_end;
    numeric_chunk_cursor_clear_chunk(cursor);
    cursor->chunk_index++;
  }

  return FALSE;
}

/* Read a numeric scalar from the current chunk into *value.
   Supports all common numeric Arrow types.
   Returns TRUE when the chunk type is supported, FALSE otherwise. */
static gboolean
read_numeric_array_value(GArrowArray *chunk, gint64 offset, gdouble *value)
{
  if (GARROW_IS_INT64_ARRAY(chunk)) {
    *value = (gdouble)garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_INT32_ARRAY(chunk)) {
    *value = (gdouble)garrow_int32_array_get_value(GARROW_INT32_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_INT16_ARRAY(chunk)) {
    *value = (gdouble)garrow_int16_array_get_value(GARROW_INT16_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_INT8_ARRAY(chunk)) {
    *value = (gdouble)garrow_int8_array_get_value(GARROW_INT8_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_UINT64_ARRAY(chunk)) {
    *value = (gdouble)garrow_uint64_array_get_value(GARROW_UINT64_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_UINT32_ARRAY(chunk)) {
    *value = (gdouble)garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_UINT16_ARRAY(chunk)) {
    *value = (gdouble)garrow_uint16_array_get_value(GARROW_UINT16_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_UINT8_ARRAY(chunk)) {
    *value = (gdouble)garrow_uint8_array_get_value(GARROW_UINT8_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_DOUBLE_ARRAY(chunk)) {
    *value = garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), offset);
    return TRUE;
  } else if (GARROW_IS_FLOAT_ARRAY(chunk)) {
    *value = (gdouble)garrow_float_array_get_value(GARROW_FLOAT_ARRAY(chunk), offset);
    return TRUE;
  }

  return FALSE;
}

/* Resolve a dictionary index for a row. garrow_dictionary_array_get_indices
   is a transfer-full API (returns a new owned wrapper), so the wrapper is
   unref'd before returning. Returns -1 for an unsupported index width or any
   other resolution failure. Callers treat idx < 0 as an empty-string sentinel,
   so "unsupported width" and a genuinely negative/overflowed index (corrupt
   file) degrade identically and safely. Callers must also bounds-check idx
   against the dictionary length before dereferencing levels. */
static gint64
dictionary_index_at(GArrowDictionaryArray *dict_array, gint64 offset)
{
  GArrowArray *indices_arr = garrow_dictionary_array_get_indices(dict_array);
  gint64 idx = -1;
  if (GARROW_IS_INT8_ARRAY(indices_arr))
    idx = garrow_int8_array_get_value(GARROW_INT8_ARRAY(indices_arr), offset);
  else if (GARROW_IS_INT16_ARRAY(indices_arr))
    idx = garrow_int16_array_get_value(GARROW_INT16_ARRAY(indices_arr), offset);
  else if (GARROW_IS_INT32_ARRAY(indices_arr))
    idx = garrow_int32_array_get_value(GARROW_INT32_ARRAY(indices_arr), offset);
  else if (GARROW_IS_INT64_ARRAY(indices_arr))
    idx = garrow_int64_array_get_value(GARROW_INT64_ARRAY(indices_arr), offset);
  else if (GARROW_IS_UINT8_ARRAY(indices_arr))
    idx = (gint64)garrow_uint8_array_get_value(GARROW_UINT8_ARRAY(indices_arr), offset);
  else if (GARROW_IS_UINT16_ARRAY(indices_arr))
    idx = (gint64)garrow_uint16_array_get_value(GARROW_UINT16_ARRAY(indices_arr), offset);
  else if (GARROW_IS_UINT32_ARRAY(indices_arr))
    idx = (gint64)garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(indices_arr), offset);
  else if (GARROW_IS_UINT64_ARRAY(indices_arr))
    idx = (gint64)garrow_uint64_array_get_value(GARROW_UINT64_ARRAY(indices_arr), offset);
  g_object_unref(indices_arr);
  return idx;
}

/* Collect the union of dictionary level strings for a key column, in
   first-seen order across chunks. This single helper is the one source of
   level ordering for both group sorting (build_dict_level_map) and result
   column rebuilding (build_dict_key_column), so the two can never disagree
   even when chunks carry differently-ordered dictionaries. Returns a
   newly-allocated GPtrArray (g_free'd elements); the caller frees it with
   g_ptr_array_free(levels, TRUE). */
static GPtrArray *
collect_dict_levels(GArrowTable *table, int col_idx)
{
  GPtrArray *levels = g_ptr_array_new();
  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, col_idx);
  guint n_chunks = chunked ? garrow_chunked_array_get_n_chunks(chunked) : 0;
  for (guint c = 0; c < n_chunks; c++) {
    GArrowArray *chunk = garrow_chunked_array_get_chunk(chunked, c);
    if (GARROW_IS_DICTIONARY_ARRAY(chunk)) {
      GArrowDictionaryArray *dict_chunk = GARROW_DICTIONARY_ARRAY(chunk);
      GArrowArray *dict_levels = garrow_dictionary_array_get_dictionary(dict_chunk);
      if (GARROW_IS_STRING_ARRAY(dict_levels)) {
        gint64 nlv = garrow_array_get_length(dict_levels);
        for (gint64 i = 0; i < nlv; i++) {
          const gchar *lv = garrow_string_array_get_string(GARROW_STRING_ARRAY(dict_levels), i);
          gboolean seen = FALSE;
          for (guint j = 0; j < levels->len; j++) {
            if (g_strcmp0((const gchar *)g_ptr_array_index(levels, j), lv) == 0) {
              seen = TRUE;
              break;
            }
          }
          if (!seen) g_ptr_array_add(levels, g_strdup(lv));
        }
      }
      g_object_unref(dict_levels);
    }
    g_object_unref(chunk);
  }
  if (chunked) g_object_unref(chunked);
  return levels;
}

/* Build a map from dictionary level string to level index (encoded i+1 so a
   missing lookup yields 0) for a key column. Used to order factor groups by
   level order, matching R's convention. Returns a newly-allocated GHashTable
   that the caller must destroy. */
static GHashTable *
build_dict_level_map(GArrowTable *table, int col_idx)
{
  GHashTable *map = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
  GPtrArray *levels = collect_dict_levels(table, col_idx);
  for (guint i = 0; i < levels->len; i++) {
    g_hash_table_insert(map,
                        g_strdup((const gchar *)g_ptr_array_index(levels, i)),
                        GINT_TO_POINTER((gint)i + 1));
  }
  g_ptr_array_free(levels, TRUE);
  return map;
}

/* Helper: extract a single cell value as a newly-allocated string.
   Caller must g_free() the returned string. */
static gchar *
cell_value_as_string(GArrowTable *table, int col_idx, gint64 row_idx)
{
  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, col_idx);
  if (chunked == NULL) return g_strdup("");

  /* Locate the chunk and offset within it */
  guint n_chunks = garrow_chunked_array_get_n_chunks(chunked);
  gint64 offset = row_idx;
  GArrowArray *chunk = NULL;
  for (guint c = 0; c < n_chunks; c++) {
    chunk = garrow_chunked_array_get_chunk(chunked, c);
    gint64 chunk_len = garrow_array_get_length(chunk);
    if (offset < chunk_len) break;
    offset -= chunk_len;
    g_object_unref(chunk);
    chunk = NULL;
  }
  g_object_unref(chunked);

  if (chunk == NULL) return g_strdup("");

  gchar *result;
  if (garrow_array_is_null(chunk, offset)) {
    g_object_unref(chunk);
    return NULL;
  } else if (GARROW_IS_INT64_ARRAY(chunk)) {
    gint64 v = garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), offset);
    result = g_strdup_printf("%" G_GINT64_FORMAT, v);
  } else if (GARROW_IS_INT32_ARRAY(chunk)) {
    gint32 v = garrow_int32_array_get_value(GARROW_INT32_ARRAY(chunk), offset);
    result = g_strdup_printf("%d", v);
  } else if (GARROW_IS_INT16_ARRAY(chunk)) {
    gint16 v = garrow_int16_array_get_value(GARROW_INT16_ARRAY(chunk), offset);
    result = g_strdup_printf("%d", v);
  } else if (GARROW_IS_INT8_ARRAY(chunk)) {
    gint8 v = garrow_int8_array_get_value(GARROW_INT8_ARRAY(chunk), offset);
    result = g_strdup_printf("%d", v);
  } else if (GARROW_IS_UINT64_ARRAY(chunk)) {
    guint64 v = garrow_uint64_array_get_value(GARROW_UINT64_ARRAY(chunk), offset);
    result = g_strdup_printf("%" G_GUINT64_FORMAT, v);
  } else if (GARROW_IS_UINT32_ARRAY(chunk)) {
    guint32 v = garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(chunk), offset);
    result = g_strdup_printf("%u", v);
  } else if (GARROW_IS_UINT16_ARRAY(chunk)) {
    guint16 v = garrow_uint16_array_get_value(GARROW_UINT16_ARRAY(chunk), offset);
    result = g_strdup_printf("%u", v);
  } else if (GARROW_IS_UINT8_ARRAY(chunk)) {
    guint8 v = garrow_uint8_array_get_value(GARROW_UINT8_ARRAY(chunk), offset);
    result = g_strdup_printf("%hhu", v);
  } else if (GARROW_IS_DOUBLE_ARRAY(chunk)) {
    gdouble v = garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), offset);
    result = g_strdup_printf("%g", v);
  } else if (GARROW_IS_FLOAT_ARRAY(chunk)) {
    gfloat v = garrow_float_array_get_value(GARROW_FLOAT_ARRAY(chunk), offset);
    result = g_strdup_printf("%g", (double)v);
  } else if (GARROW_IS_BOOLEAN_ARRAY(chunk)) {
    gboolean v = garrow_boolean_array_get_value(GARROW_BOOLEAN_ARRAY(chunk), offset);
    result = g_strdup(v ? "true" : "false");
  } else if (GARROW_IS_DICTIONARY_ARRAY(chunk)) {
    /* Dictionary (factor) column: resolve the row's index to its level
       string. Only string dictionaries are supported for T factors. */
    GArrowDictionaryArray *dict_arr = GARROW_DICTIONARY_ARRAY(chunk);
    GArrowArray *dict_levels = garrow_dictionary_array_get_dictionary(dict_arr);
    if (GARROW_IS_STRING_ARRAY(dict_levels)) {
      gint64 idx = dictionary_index_at(dict_arr, offset);
      gint64 n_levels = garrow_array_get_length(dict_levels);
      if (idx < 0 || idx >= n_levels) {
        result = g_strdup("");
      } else {
        result = g_strdup(garrow_string_array_get_string(GARROW_STRING_ARRAY(dict_levels), idx));
      }
    } else {
      result = g_strdup("");
    }
    g_object_unref(dict_levels);
  } else if (GARROW_IS_STRING_ARRAY(chunk)) {
    result = garrow_string_array_get_string(GARROW_STRING_ARRAY(chunk), offset);
  } else {
    result = g_strdup("");
  }
  g_object_unref(chunk);
  return result;
}

/* Context for sorting groups by key values */
typedef struct {
  GArrowTable *table;
  int n_keys;
  int *key_indices;
  int *key_types; /* 0=Int64, 1=Float64, 3=String, 8=Dictionary, etc. (uses arrow_type_of_tag logic) */
  gchar ***group_key_values;
  GHashTable **dict_level_maps; /* per-key level string → level index (NULL for non-dictionary) */
} GroupedTableSortContext;

/* Helper to compare group key values for sorting. Matches OCaml's group order. */
static int
compare_group_keys(gconstpointer a, gconstpointer b, gpointer user_data)
{
  GroupedTableSortContext *ctx = (GroupedTableSortContext *)user_data;
  int g1 = *(int *)a;
  int g2 = *(int *)b;

  for (int k = 0; k < ctx->n_keys; k++) {
    const char *s1 = ctx->group_key_values[g1][k];
    const char *s2 = ctx->group_key_values[g2][k];

    /* Handle NAs (stored as NULL in key strings) */
    if (!s1 && s2) return 1;  /* NAs last */
    if (s1 && !s2) return -1;
    if (!s1 && !s2) continue;

    int type_tag = ctx->key_types[k];
    if (type_tag == 0) { /* Int64 */
      gint64 v1 = g_ascii_strtoll(s1, NULL, 10);
      gint64 v2 = g_ascii_strtoll(s2, NULL, 10);
      if (v1 < v2) return -1;
      if (v1 > v2) return 1;
    } else if (type_tag == 1) { /* Float64 */
      gdouble v1 = g_ascii_strtod(s1, NULL);
      gdouble v2 = g_ascii_strtod(s2, NULL);
      if (v1 < v2) return -1;
      if (v1 > v2) return 1;
    } else if (type_tag == 8) { /* Dictionary (factor): order by level index */
      GHashTable *map = ctx->dict_level_maps ? ctx->dict_level_maps[k] : NULL;
      gint64 i1 = 0, i2 = 0;
      if (map) {
        i1 = GPOINTER_TO_INT(g_hash_table_lookup(map, s1));
        i2 = GPOINTER_TO_INT(g_hash_table_lookup(map, s2));
      }
      if (i1 < i2) return -1;
      if (i1 > i2) return 1;
    } else {
      /* Default string comparison */
      int res = strcmp(s1, s2);
      if (res != 0) return res;
    }
  }
  return 0;
}

/* Group-by: hash-based grouping of table rows by key columns.
   Args: table_ptr (nativeint), key_names (string list)
   Returns: Some(grouped_table_ptr) or None on failure. */
CAMLprim value caml_arrow_table_group_by(value v_ptr, value v_key_names) {
  CAMLparam2(v_ptr, v_key_names);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowSchema *schema = garrow_table_get_schema(table);

  /* Count and resolve key column names → indices */
  int n_keys = 0;
  value iter = v_key_names;
  while (iter != Val_emptylist) {
    n_keys++;
    iter = Field(iter, 1);
  }
  if (n_keys == 0) {
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  int *key_indices = (int *)malloc(sizeof(int) * n_keys);
  int *key_types = (int *)malloc(sizeof(int) * n_keys);
  gchar **key_names = (gchar **)malloc(sizeof(gchar *) * n_keys);
  iter = v_key_names;
  for (int i = 0; i < n_keys; i++) {
    value head = Field(iter, 0);
    const char *name = String_val(head);
    key_names[i] = g_strdup(name);
    key_indices[i] = garrow_schema_get_field_index(schema, name);
    if (key_indices[i] < 0) {
      /* Key column not found — clean up and return None */
      for (int j = 0; j <= i; j++) g_free(key_names[j]);
      free(key_names);
      free(key_indices);
      free(key_types);
      g_object_unref(schema);
      CAMLreturn(Val_none);
    }

    /* Extract type tag for sorting */
    GArrowField *field = garrow_schema_get_field(schema, key_indices[i]);
    GArrowDataType *dtype = garrow_field_get_data_type(field);
    if (GARROW_IS_INT8_DATA_TYPE(dtype) || GARROW_IS_INT16_DATA_TYPE(dtype) ||
        GARROW_IS_INT32_DATA_TYPE(dtype) || GARROW_IS_INT64_DATA_TYPE(dtype) ||
        GARROW_IS_UINT8_DATA_TYPE(dtype) || GARROW_IS_UINT16_DATA_TYPE(dtype) ||
        GARROW_IS_UINT32_DATA_TYPE(dtype) || GARROW_IS_UINT64_DATA_TYPE(dtype))
                                                  key_types[i] = 0; /* ArrowInt64 */
    else if (GARROW_IS_DOUBLE_DATA_TYPE(dtype))   key_types[i] = 1; /* ArrowFloat64 */
    else if (GARROW_IS_BOOLEAN_DATA_TYPE(dtype))  key_types[i] = 2; /* ArrowBoolean */
    else if (GARROW_IS_STRING_DATA_TYPE(dtype) ||
             GARROW_IS_LARGE_STRING_DATA_TYPE(dtype))
                                                  key_types[i] = 3; /* ArrowString */
    else if (GARROW_IS_DATE32_DATA_TYPE(dtype) ||
             GARROW_IS_DATE64_DATA_TYPE(dtype))   key_types[i] = 7; /* ArrowDate */
    else if (GARROW_IS_DICTIONARY_DATA_TYPE(dtype)) key_types[i] = 8; /* Dictionary (factor) */
    else                                          key_types[i] = 6; /* Other/Null */

    g_object_unref(field);
    /* dtype is transfer none, do not unref */
    iter = Field(iter, 1);
  }
  g_object_unref(schema);

  /* Build composite key string for each row and group using GHashTable */
  GHashTable *group_map = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
  /* GHashTable handles resizing automatically. There is no public pre-sizing API. */

  /* Track insertion order */
  GPtrArray *group_order = g_ptr_array_new(); /* stores owned copies of key strings */
  /* Store row indices per group as GArray of ints */
  GPtrArray *group_rows = g_ptr_array_new();  /* GArray<int>* per group */
  /* Store per-group key values: GPtrArray of gchar** arrays */
  GPtrArray *group_key_vals = g_ptr_array_new();

  if (n_keys <= 0) {
    for (int j = 0; j < n_keys; j++) g_free(key_names[j]);
    free(key_names); free(key_indices); free(key_types);
    g_ptr_array_free(group_order, TRUE);
    g_ptr_array_free(group_rows, TRUE);
    g_ptr_array_free(group_key_vals, TRUE);
    g_hash_table_destroy(group_map);
    CAMLreturn(Val_none);
  }
  size_t n_keys_u = (size_t)n_keys;
  if (n_keys_u > SIZE_MAX / sizeof(GArrowChunkedArray *)) {
    for (int j = 0; j < n_keys; j++) g_free(key_names[j]);
    free(key_names); free(key_indices); free(key_types);
    g_ptr_array_free(group_order, TRUE);
    g_ptr_array_free(group_rows, TRUE);
    g_ptr_array_free(group_key_vals, TRUE);
    g_hash_table_destroy(group_map);
    CAMLreturn(Val_none);
  }

  /* Pre-fetch columns for aggregation loop */
  GArrowChunkedArray **key_cols = (GArrowChunkedArray **)malloc(sizeof(GArrowChunkedArray *) * n_keys_u);
  if (key_cols == NULL) {
    for (int j = 0; j < n_keys; j++) g_free(key_names[j]);
    free(key_names); free(key_indices); free(key_types);
    g_ptr_array_free(group_order, TRUE);
    g_ptr_array_free(group_rows, TRUE);
    g_ptr_array_free(group_key_vals, TRUE);
    g_hash_table_destroy(group_map);
    CAMLreturn(Val_none);
  }
  for (int k = 0; k < n_keys; k++) {
    key_cols[k] = garrow_table_get_column_data(table, key_indices[k]);
    if (key_cols[k] == NULL) {
      for (int j = 0; j < k; j++) g_object_unref(key_cols[j]);
      free(key_cols);
      for (int j = 0; j < n_keys; j++) g_free(key_names[j]);
      free(key_names); free(key_indices); free(key_types);
      g_ptr_array_free(group_order, TRUE);
      g_ptr_array_free(group_rows, TRUE);
      g_ptr_array_free(group_key_vals, TRUE);
      g_hash_table_destroy(group_map);
      CAMLreturn(Val_none);
    }
  }

  /* Pre-resolve chunk structures for sequential scanning.
     Instead of calling garrow_chunked_array_get_chunk per row per key,
     pre-fetch all chunks and their boundary offsets once. */
  typedef struct {
    guint n_chunks;
    GArrowArray **chunks;
    gint64 *chunk_starts;
    gint64 *chunk_ends;        /* Pre-calculated chunk end boundaries */
    guint cur_chunk;           /* Current chunk for sequential scan */
    int type_tag;              /* Pre-determined type for fast dispatch:
                                  0=int64, 1=int32, 2=int16, 3=uint32,
                                  4=double, 5=float, 6=bool, 7=string, -1=other */
  } PreResolvedCol;

  if (n_keys_u > SIZE_MAX / sizeof(PreResolvedCol)) {
    for (int k2 = 0; k2 < n_keys; k2++) g_object_unref(key_cols[k2]);
    free(key_cols); free(key_names); free(key_indices); free(key_types);
    g_ptr_array_free(group_order, TRUE);
    g_ptr_array_free(group_rows, TRUE);
    g_ptr_array_free(group_key_vals, TRUE);
    g_hash_table_destroy(group_map);
    CAMLreturn(Val_none);
  }
  PreResolvedCol *pre_cols = (PreResolvedCol *)malloc(sizeof(PreResolvedCol) * n_keys_u);
  if (pre_cols == NULL) {
    for (int k2 = 0; k2 < n_keys; k2++) g_object_unref(key_cols[k2]);
    free(key_cols); free(key_names); free(key_indices); free(key_types);
    CAMLreturn(Val_none);
  }
  for (int k = 0; k < n_keys; k++) {
    GArrowChunkedArray *chunked = key_cols[k];
    guint nc = garrow_chunked_array_get_n_chunks(chunked);
    pre_cols[k].n_chunks = nc;
    pre_cols[k].chunks = (GArrowArray **)malloc(sizeof(GArrowArray *) * nc);
    pre_cols[k].chunk_starts = (gint64 *)malloc(sizeof(gint64) * nc);
    pre_cols[k].chunk_ends = (gint64 *)malloc(sizeof(gint64) * nc);
    pre_cols[k].cur_chunk = 0;
    pre_cols[k].type_tag = -1;
    gint64 start = 0;
    for (guint c = 0; c < nc; c++) {
      pre_cols[k].chunks[c] = garrow_chunked_array_get_chunk(chunked, c);
      gint64 len = garrow_array_get_length(pre_cols[k].chunks[c]);
      pre_cols[k].chunk_starts[c] = start;
      pre_cols[k].chunk_ends[c] = start + len;
      start += len;
      /* Determine type tag from first non-empty chunk */
      if (c == 0 && len > 0) {
        GArrowArray *fc = pre_cols[k].chunks[c];
        if (GARROW_IS_INT64_ARRAY(fc))       pre_cols[k].type_tag = 0;
        else if (GARROW_IS_INT32_ARRAY(fc))  pre_cols[k].type_tag = 1;
        else if (GARROW_IS_INT16_ARRAY(fc))  pre_cols[k].type_tag = 2;
        else if (GARROW_IS_UINT32_ARRAY(fc)) pre_cols[k].type_tag = 3;
        else if (GARROW_IS_DOUBLE_ARRAY(fc)) pre_cols[k].type_tag = 4;
        else if (GARROW_IS_FLOAT_ARRAY(fc))  pre_cols[k].type_tag = 5;
        else if (GARROW_IS_BOOLEAN_ARRAY(fc)) pre_cols[k].type_tag = 6;
        else if (GARROW_IS_STRING_ARRAY(fc)) pre_cols[k].type_tag = 7;
        else if (GARROW_IS_DICTIONARY_ARRAY(fc)) pre_cols[k].type_tag = 8;
      }
    }
  }

  for (gint64 r = 0; r < nrows; r++) {
    /* Build composite key: "val1\x1Fval2\x1F..." using Unit Separator (U+001F)
       which cannot appear in typical string data. */
    GString *key_buf = g_string_new(NULL);
    gchar **row_keys = (gchar **)malloc(sizeof(gchar *) * n_keys);
    for (int k = 0; k < n_keys; k++) {
      if (k > 0) g_string_append_c(key_buf, '\x1F');
      
      /* Use pre-resolved chunks for O(1) amortized sequential access */
      PreResolvedCol *pc = &pre_cols[k];
      /* Advance cursor to correct chunk (sequential — O(1) amortized) */
      while (pc->cur_chunk < pc->n_chunks &&
             r >= pc->chunk_ends[pc->cur_chunk]) {
        pc->cur_chunk++;
      }
      
      gchar *cell;
      if (pc->cur_chunk >= pc->n_chunks) {
        cell = g_strdup("");
      } else {
        GArrowArray *chunk = pc->chunks[pc->cur_chunk];
        gint64 offset = r - pc->chunk_starts[pc->cur_chunk];
        if (garrow_array_is_null(chunk, offset)) {
          cell = NULL;
        } else {
          /* Use pre-determined type tag to avoid per-row GARROW_IS_* checks */
          char stack_buf[32];
          switch (pc->type_tag) {
          case 0: /* int64 */
            snprintf(stack_buf, sizeof(stack_buf), "%" G_GINT64_FORMAT,
              garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), offset));
            cell = g_strdup(stack_buf);
            break;
          case 1: /* int32 */
            snprintf(stack_buf, sizeof(stack_buf), "%d",
              garrow_int32_array_get_value(GARROW_INT32_ARRAY(chunk), offset));
            cell = g_strdup(stack_buf);
            break;
          case 2: /* int16 */
            snprintf(stack_buf, sizeof(stack_buf), "%d",
              garrow_int16_array_get_value(GARROW_INT16_ARRAY(chunk), offset));
            cell = g_strdup(stack_buf);
            break;
          case 3: /* uint32 */
            snprintf(stack_buf, sizeof(stack_buf), "%u",
              garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(chunk), offset));
            cell = g_strdup(stack_buf);
            break;
          case 4: /* double */
            snprintf(stack_buf, sizeof(stack_buf), "%g",
              garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), offset));
            cell = g_strdup(stack_buf);
            break;
          case 5: /* float */
            snprintf(stack_buf, sizeof(stack_buf), "%g",
              (double)garrow_float_array_get_value(GARROW_FLOAT_ARRAY(chunk), offset));
            cell = g_strdup(stack_buf);
            break;
          case 6: /* boolean */
            cell = g_strdup(garrow_boolean_array_get_value(
              GARROW_BOOLEAN_ARRAY(chunk), offset) ? "true" : "false");
            break;
          case 7: /* string */
            cell = garrow_string_array_get_string(GARROW_STRING_ARRAY(chunk), offset);
            break;
          case 8: /* dictionary (factor) */
            {
              GArrowDictionaryArray *dict_arr = GARROW_DICTIONARY_ARRAY(chunk);
              GArrowArray *dict_levels = garrow_dictionary_array_get_dictionary(dict_arr);
              if (GARROW_IS_STRING_ARRAY(dict_levels)) {
                gint64 idx = dictionary_index_at(dict_arr, offset);
                gint64 n_levels = garrow_array_get_length(dict_levels);
                if (idx < 0 || idx >= n_levels) {
                  cell = g_strdup("");
                } else {
                  cell = g_strdup(garrow_string_array_get_string(GARROW_STRING_ARRAY(dict_levels), idx));
                }
              } else {
                cell = g_strdup("");
              }
              g_object_unref(dict_levels);
            }
            break;
          default:
            cell = g_strdup("");
            break;
          }
        }
      }
      
      g_string_append(key_buf, cell ? cell : "N");
      row_keys[k] = cell; /* ownership transferred to row_keys */
    }
    gchar *key_str = g_string_free(key_buf, FALSE);

    gpointer group_idx_ptr = g_hash_table_lookup(group_map, key_str);
    if (group_idx_ptr == NULL) {
      /* New group — lookup returns NULL only for non-existent keys
         since we store group_idx + 1 (always >= 1) */
      int group_idx = group_order->len;
      g_hash_table_insert(group_map, g_strdup(key_str), GINT_TO_POINTER(group_idx + 1)); /* +1 to distinguish from NULL */
      g_ptr_array_add(group_order, g_strdup(key_str));
      GArray *rows = g_array_new(FALSE, FALSE, sizeof(gint64));
      gint64 ri = (gint64)r;
      g_array_append_val(rows, ri);
      g_ptr_array_add(group_rows, rows);
      /* Store key values for this group (take ownership of row_keys) */
      g_ptr_array_add(group_key_vals, row_keys);
    } else {
      /* Existing group */
      int group_idx = GPOINTER_TO_INT(group_idx_ptr) - 1;
      GArray *rows = (GArray *)g_ptr_array_index(group_rows, group_idx);
      gint64 ri = (gint64)r;
      g_array_append_val(rows, ri);
      /* Free duplicate row_keys for existing group */
      for (int k = 0; k < n_keys; k++) g_free(row_keys[k]);
      free(row_keys);
    }
    g_free(key_str);
  }

  /* Build the GroupedTable result and sort it */
  int n_groups = group_order->len;

  /* Reorder groups based on key values to match OCaml's sorted order */
  int *group_permutation = (int *)malloc(sizeof(int) * n_groups);
  for (int i = 0; i < n_groups; i++) group_permutation[i] = i;

  /* Pre-build level maps for dictionary keys so factor groups sort by level
     order (R-compatible), not by printed level string. */
  GHashTable **dict_level_maps = (GHashTable **)calloc((size_t)n_keys, sizeof(GHashTable *));
  for (int k = 0; k < n_keys; k++) {
    if (key_types[k] == 8) {
      dict_level_maps[k] = build_dict_level_map(table, key_indices[k]);
    }
  }

  GroupedTableSortContext sort_ctx = {
    .table = table,
    .n_keys = n_keys,
    .key_indices = key_indices,
    .key_types = key_types,
    .group_key_values = (gchar ***)group_key_vals->pdata,
    .dict_level_maps = dict_level_maps
  };

#if GLIB_CHECK_VERSION(2, 82, 0)
  g_sort_array(group_permutation, n_groups, sizeof(int),
               compare_group_keys, &sort_ctx);
#else
  g_qsort_with_data(group_permutation, n_groups, sizeof(int),
                    compare_group_keys, &sort_ctx);
#endif

  for (int k = 0; k < n_keys; k++) {
    if (dict_level_maps[k]) g_hash_table_unref(dict_level_maps[k]);
  }
  free(dict_level_maps);

  GroupedTable *gt = (GroupedTable *)malloc(sizeof(GroupedTable));
  gt->table = g_object_ref(table);
  gt->n_groups = n_groups;
  gt->n_keys = n_keys;
  gt->key_names = key_names;
  gt->group_sizes = (int *)malloc(sizeof(int) * n_groups);
  gt->group_row_indices = (gint64 **)malloc(sizeof(gint64 *) * n_groups);
  gt->group_key_values = (gchar ***)malloc(sizeof(gchar **) * n_groups);

  for (int i = 0; i < n_groups; i++) {
    int g = group_permutation[i];
    GArray *rows = (GArray *)g_ptr_array_index(group_rows, g);
    gt->group_sizes[i] = rows->len;
    gt->group_row_indices[i] = (gint64 *)malloc(sizeof(gint64) * rows->len);
    memcpy(gt->group_row_indices[i], rows->data, sizeof(gint64) * rows->len);
    /* GArray itself will be free'd later, but we need to manage row_keys ownership */

    /* Copy key values for this group */
    gt->group_key_values[i] = (gchar **)g_ptr_array_index(group_key_vals, g);
  }

  /* Cleanup unused group arrays and strings */
  for (int g = 0; g < n_groups; g++) {
    GArray *rows = (GArray *)g_ptr_array_index(group_rows, g);
    g_array_free(rows, TRUE);

    gchar *composite_key = (gchar *)g_ptr_array_index(group_order, g);
    g_free(composite_key);
  }

  free(group_permutation);
  free(key_types);
  free(key_indices);
  g_ptr_array_free(group_order, TRUE);
  g_ptr_array_free(group_rows, TRUE);
  g_ptr_array_free(group_key_vals, TRUE);
  g_hash_table_destroy(group_map);

  for (int k = 0; k < n_keys; k++) g_object_unref(key_cols[k]);
  free(key_cols);

  /* Free pre-resolved column structures */
  for (int k = 0; k < n_keys; k++) {
    for (guint c = 0; c < pre_cols[k].n_chunks; c++) {
      g_object_unref(pre_cols[k].chunks[c]);
    }
    free(pre_cols[k].chunks);
    free(pre_cols[k].chunk_starts);
    free(pre_cols[k].chunk_ends);
  }
  free(pre_cols);

  v_result = caml_alloc(1, 0); /* Some(...) */
  Store_field(v_result, 0, caml_copy_nativeint((intnat)gt));
  CAMLreturn(v_result);
}


/* Helper: get a numeric value from a column cursor at a given row index.
   Sets *is_null when the row is outside the available chunks or the value is
   null. Sets *value to the extracted numeric value when the function returns
   TRUE and the cell is non-null. Returns FALSE only when the underlying chunk
   type is unsupported for native aggregation. */
static gboolean
get_numeric_value(NumericChunkCursor *cursor, gint64 row_idx, gboolean *is_null, gdouble *value)
{
  *is_null = FALSE;
  *value = 0.0;

  gint64 offset = 0;
  if (!numeric_chunk_cursor_seek(cursor, row_idx, &offset)) {
    *is_null = TRUE;
    return TRUE;
  }

  if (garrow_array_is_null(cursor->chunk, offset)) {
    *is_null = TRUE;
    return TRUE;
  }

  return read_numeric_array_value(cursor->chunk, offset, value);
}

/* Helper: stringify a value from a chunked array at a given row index for
   native distinct counting. The returned string is owned by the caller. */
static gboolean
get_distinct_key_string(GArrowChunkedArray *chunked, gint64 row_idx, gchar **out_key)
{
  *out_key = NULL;

  gint64 offset = row_idx;
  GArrowArray *chunk = NULL;
  guint n_chunks = garrow_chunked_array_get_n_chunks(chunked);

  for (guint c = 0; c < n_chunks; c++) {
    chunk = garrow_chunked_array_get_chunk(chunked, c);
    gint64 chunk_len = garrow_array_get_length(chunk);
    if (offset < chunk_len) break;
    offset -= chunk_len;
    g_object_unref(chunk);
    chunk = NULL;
  }

  if (chunk == NULL) {
    return FALSE;
  }

  if (garrow_array_is_null(chunk, offset)) {
    *out_key = g_strdup("N:");
    g_object_unref(chunk);
    return TRUE;
  }

  if (GARROW_IS_INT64_ARRAY(chunk)) {
    *out_key = g_strdup_printf("I:%" G_GINT64_FORMAT,
      garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), offset));
  } else if (GARROW_IS_INT32_ARRAY(chunk)) {
    *out_key = g_strdup_printf("I:%d",
      garrow_int32_array_get_value(GARROW_INT32_ARRAY(chunk), offset));
  } else if (GARROW_IS_INT16_ARRAY(chunk)) {
    *out_key = g_strdup_printf("I:%d",
      garrow_int16_array_get_value(GARROW_INT16_ARRAY(chunk), offset));
  } else if (GARROW_IS_UINT64_ARRAY(chunk)) {
    *out_key = g_strdup_printf("U:%" G_GUINT64_FORMAT,
      garrow_uint64_array_get_value(GARROW_UINT64_ARRAY(chunk), offset));
  } else if (GARROW_IS_UINT32_ARRAY(chunk)) {
    *out_key = g_strdup_printf("U:%u",
      garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(chunk), offset));
  } else if (GARROW_IS_UINT16_ARRAY(chunk)) {
    *out_key = g_strdup_printf("U:%u",
      garrow_uint16_array_get_value(GARROW_UINT16_ARRAY(chunk), offset));
  } else if (GARROW_IS_DOUBLE_ARRAY(chunk)) {
    /* 17 digits for double / 9 digits for float are enough to round-trip the
       binary value, so distinct numeric values remain distinct string keys. */
    *out_key = g_strdup_printf("F:%.17g",
      garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), offset));
  } else if (GARROW_IS_FLOAT_ARRAY(chunk)) {
    *out_key = g_strdup_printf("F:%.9g",
      (double)garrow_float_array_get_value(GARROW_FLOAT_ARRAY(chunk), offset));
  } else if (GARROW_IS_BOOLEAN_ARRAY(chunk)) {
    *out_key = g_strdup(garrow_boolean_array_get_value(GARROW_BOOLEAN_ARRAY(chunk), offset) ? "B:1" : "B:0");
  } else if (GARROW_IS_STRING_ARRAY(chunk)) {
    gchar *text = garrow_string_array_get_string(GARROW_STRING_ARRAY(chunk), offset);
    *out_key = g_strconcat("S:", text, NULL);
    g_free(text);
  } else if (GARROW_IS_DATE32_ARRAY(chunk)) {
    *out_key = g_strdup_printf("D:%d",
      garrow_date32_array_get_value(GARROW_DATE32_ARRAY(chunk), offset));
  } else {
    g_object_unref(chunk);
    return FALSE;
  }

  g_object_unref(chunk);
  return TRUE;
}

/* Helper: build a dictionary (factor) key column for a grouped-table result.
   Reconstructs indices + levels so the output preserves factor levels and
   ordered-ness (the schema field keeps the original dictionary type).
   Fills *out_chunked with a new chunked array; the caller owns the ref. */
static void
build_dict_key_column(GroupedTable *gt, int k, int col_idx,
                      GArrowDataType *dtype, GArrowChunkedArray **out_chunked)
{
  GError *err = NULL;

  /* Union of level strings in the shared canonical order (first-seen across
     chunks) — the same order build_dict_level_map uses for sorting, so the
     rebuilt dictionary is always consistent with the group order. */
  GPtrArray *levels = collect_dict_levels(gt->table, col_idx);

  /* Hash map from level string to level index (encoded i+1 so a missing
     lookup yields NULL), built from the same collected levels so ordering
     stays consistent; gives O(1) group lookups below. */
  GHashTable *lv_map = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
  for (guint i = 0; i < levels->len; i++) {
    g_hash_table_insert(lv_map,
                        g_strdup((const gchar *)g_ptr_array_index(levels, i)),
                        GINT_TO_POINTER((gint)i + 1));
  }

  gboolean dict_ordered = FALSE;
  if (GARROW_IS_DICTIONARY_DATA_TYPE(dtype)) {
    dict_ordered = garrow_dictionary_data_type_is_ordered(
      GARROW_DICTIONARY_DATA_TYPE(dtype));
  }

  /* Build int32 indices array: map each group's level string to a level index. */
  GArrowInt32ArrayBuilder *idx_builder = garrow_int32_array_builder_new();
  for (int g = 0; g < gt->n_groups; g++) {
    const gchar *lvl = gt->group_key_values[g][k];
    if (lvl == NULL) {
      garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(idx_builder), &err);
    } else {
      gpointer lvl_ptr = g_hash_table_lookup(lv_map, lvl);
      gint32 lv_idx = lvl_ptr ? GPOINTER_TO_INT(lvl_ptr) - 1 : -1;
      if (lv_idx < 0) {
        garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(idx_builder), &err);
      } else {
        garrow_int32_array_builder_append_value(idx_builder, lv_idx, &err);
      }
    }
    if (err) { g_error_free(err); err = NULL; }
  }
  GArrowArray *idx_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(idx_builder), &err);
  g_object_unref(idx_builder);

  /* Build string levels array from the collected union. */
  GArrowStringArrayBuilder *lv_builder = garrow_string_array_builder_new();
  for (guint i = 0; i < levels->len; i++) {
    garrow_string_array_builder_append_string(lv_builder,
      (const gchar *)g_ptr_array_index(levels, i), &err);
    if (err) { g_error_free(err); err = NULL; }
  }
  GArrowArray *lv_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(lv_builder), &err);
  g_object_unref(lv_builder);
  g_hash_table_destroy(lv_map);
  g_ptr_array_free(levels, TRUE);

  /* If either array failed to build, fall back to a plain string column so the
     result is still usable rather than crashing on a NULL dictionary member. */
  if (idx_arr == NULL || lv_arr == NULL) {
    if (idx_arr) g_object_unref(idx_arr);
    if (lv_arr) g_object_unref(lv_arr);
    GArrowStringArrayBuilder *fallback = garrow_string_array_builder_new();
    for (int g = 0; g < gt->n_groups; g++) {
      if (gt->group_key_values[g][k] == NULL) {
        garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(fallback), &err);
      } else {
        garrow_string_array_builder_append_string(fallback, gt->group_key_values[g][k], &err);
      }
      if (err) { g_error_free(err); err = NULL; }
    }
    GArrowArray *farr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(fallback), &err);
    g_object_unref(fallback);
    GList *flist = g_list_append(NULL, farr);
    *out_chunked = garrow_chunked_array_new(flist, &err);
    g_list_free_full(flist, g_object_unref);
    if (err) { g_error_free(err); err = NULL; }
    return;
  }

  GArrowDataType *idx_dtype = (GArrowDataType *)garrow_int32_data_type_new();
  GArrowDataType *val_dtype = (GArrowDataType *)garrow_string_data_type_new();
  GArrowDataType *dict_dtype = (GArrowDataType *)garrow_dictionary_data_type_new(
    idx_dtype, val_dtype, dict_ordered);
  g_object_unref(idx_dtype);
  g_object_unref(val_dtype);

  GArrowDictionaryArray *dict_arr_obj =
    garrow_dictionary_array_new(dict_dtype, idx_arr, lv_arr, &err);
  g_object_unref(idx_arr);
  g_object_unref(lv_arr);
  g_object_unref(dict_dtype);

  GList *chunk_list = g_list_append(NULL, dict_arr_obj);
  *out_chunked = garrow_chunked_array_new(chunk_list, &err);
  g_list_free_full(chunk_list, g_object_unref);

  if (err) { g_error_free(err); err = NULL; }
}

/* Helper: build a result table from grouped aggregation.
   Creates a table with key columns + one aggregated value column.
   key_values[g][k] are the key column values, agg_values[g] is the aggregated value.
   agg_col_name is the name of the aggregated column. */
static GArrowTable *
build_aggregation_result(GroupedTable *gt, const char *agg_col_name,
                         gdouble *agg_values, gboolean *agg_nulls,
                         gboolean is_int)
{
  GError *error = NULL;
  int ncols = gt->n_keys + 1;
  GList *fields_list = NULL;
  GArrowChunkedArray **columns = (GArrowChunkedArray **)malloc(sizeof(GArrowChunkedArray *) * ncols);

  /* Determine key column types from original table schema */
  GArrowSchema *orig_schema = garrow_table_get_schema(gt->table);

  for (int k = 0; k < gt->n_keys; k++) {
    gint idx = garrow_schema_get_field_index(orig_schema, gt->key_names[k]);
    GArrowField *orig_field = garrow_schema_get_field(orig_schema, idx);
    GArrowDataType *dtype = garrow_field_get_data_type(orig_field);

    /* Build the key column array for this key */
    if (GARROW_IS_INT64_DATA_TYPE(dtype)) {
      GArrowInt64ArrayBuilder *builder = garrow_int64_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (gt->group_key_values[g][k] == NULL) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          gint64 v = g_ascii_strtoll(gt->group_key_values[g][k], NULL, 10);
          garrow_int64_array_builder_append_value(builder, v, &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[k] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);
    } else if (GARROW_IS_DOUBLE_DATA_TYPE(dtype)) {
      GArrowDoubleArrayBuilder *builder = garrow_double_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (gt->group_key_values[g][k] == NULL) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          gdouble v = g_ascii_strtod(gt->group_key_values[g][k], NULL);
          garrow_double_array_builder_append_value(builder, v, &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[k] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);
    } else if (GARROW_IS_DICTIONARY_DATA_TYPE(dtype)) {
      /* Dictionary (factor) key column: rebuild a dictionary array so the
         result preserves factor levels and ordered-ness. */
      build_dict_key_column(gt, k, idx, dtype, &columns[k]);
    } else {
      /* Default to string for key columns */
      GArrowStringArrayBuilder *builder = garrow_string_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (gt->group_key_values[g][k] == NULL) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          garrow_string_array_builder_append_string(builder, gt->group_key_values[g][k], &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[k] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);
    }

    GArrowField *new_field = garrow_field_new(gt->key_names[k], dtype);
    fields_list = g_list_append(fields_list, new_field);
    g_object_unref(orig_field);
  }
  g_object_unref(orig_schema);

  if (is_int) {
    GArrowInt64ArrayBuilder *agg_builder = garrow_int64_array_builder_new();
    for (int g = 0; g < gt->n_groups; g++) {
      if (agg_nulls[g]) {
        garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(agg_builder), &error);
      } else {
        garrow_int64_array_builder_append_value(agg_builder, (gint64)agg_values[g], &error);
      }
      if (error) { g_error_free(error); error = NULL; }
    }
    GArrowArray *agg_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(agg_builder), &error);
    GList *agg_chunk_list = g_list_append(NULL, agg_arr);
    columns[gt->n_keys] = garrow_chunked_array_new(agg_chunk_list, &error);
    g_list_free_full(agg_chunk_list, g_object_unref);
    g_object_unref(agg_builder);

    GArrowInt64DataType *int_type = garrow_int64_data_type_new();
    GArrowField *agg_field = garrow_field_new(agg_col_name, GARROW_DATA_TYPE(int_type));
    fields_list = g_list_append(fields_list, agg_field);
    g_object_unref(int_type);
  } else {
    /* Build the aggregated value column (always Float64) */
    GArrowDoubleArrayBuilder *agg_builder = garrow_double_array_builder_new();
    for (int g = 0; g < gt->n_groups; g++) {
      if (agg_nulls[g]) {
        garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(agg_builder), &error);
      } else {
        garrow_double_array_builder_append_value(agg_builder, agg_values[g], &error);
      }
      if (error) { g_error_free(error); error = NULL; }
    }
    GArrowArray *agg_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(agg_builder), &error);
    GList *agg_chunk_list = g_list_append(NULL, agg_arr);
    columns[gt->n_keys] = garrow_chunked_array_new(agg_chunk_list, &error);
    g_list_free_full(agg_chunk_list, g_object_unref);
    g_object_unref(agg_builder);

    GArrowDoubleDataType *double_type = garrow_double_data_type_new();
    GArrowField *agg_field = garrow_field_new(agg_col_name, GARROW_DATA_TYPE(double_type));
    fields_list = g_list_append(fields_list, agg_field);
    g_object_unref(double_type);
  }

  /* Build result table */
  GArrowSchema *result_schema = garrow_schema_new(fields_list);
  GArrowTable *result = garrow_table_new_chunked_arrays(result_schema, columns, ncols, &error);

  g_list_free_full(fields_list, g_object_unref);
  for (int i = 0; i < ncols; i++) {
    if (columns[i]) g_object_unref(columns[i]);
  }
  free(columns);
  g_object_unref(result_schema);

  if (result == NULL && error) g_error_free(error);
  return result;
}

/* Sum aggregation per group.
   Args: grouped_table_ptr, column_name
   Returns: Some(result_table_ptr) or None */
CAMLprim value caml_arrow_group_sum(value v_grouped_ptr, value v_col_name) {
  CAMLparam2(v_grouped_ptr, v_col_name);
  CAMLlocal1(v_result);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_grouped_ptr);
  const char *col_name = String_val(v_col_name);

  /* Find column index */
  GArrowSchema *schema = garrow_table_get_schema(gt->table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (col_idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *chunked = garrow_table_get_column_data(gt->table, col_idx);
  if (chunked == NULL) CAMLreturn(Val_none);

  gdouble *sums = (gdouble *)calloc(gt->n_groups, sizeof(gdouble));
  gboolean *nulls = (gboolean *)calloc(gt->n_groups, sizeof(gboolean));

  for (int g = 0; g < gt->n_groups; g++) {
    NumericChunkCursor cursor;
    numeric_chunk_cursor_init(&cursor, chunked);
    gdouble sum = 0.0;
    gboolean all_null = TRUE;
    for (int r = 0; r < gt->group_sizes[g]; r++) {
      gboolean is_null;
      gdouble val = 0.0;
      if (!get_numeric_value(&cursor, gt->group_row_indices[g][r], &is_null, &val)) {
        numeric_chunk_cursor_destroy(&cursor);
        g_object_unref(chunked);
        free(sums);
        free(nulls);
        CAMLreturn(Val_none);
      }
      if (!is_null) {
        sum += val;
        all_null = FALSE;
      }
    }
    numeric_chunk_cursor_destroy(&cursor);
    sums[g] = sum;
    nulls[g] = all_null;
  }

  g_object_unref(chunked);

  GArrowTable *result = build_aggregation_result(gt, col_name, sums, nulls, FALSE);
  free(sums);
  free(nulls);

  if (result == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Mean aggregation per group.
   Args: grouped_table_ptr, column_name
   Returns: Some(result_table_ptr) or None */
CAMLprim value caml_arrow_group_mean(value v_grouped_ptr, value v_col_name) {
  CAMLparam2(v_grouped_ptr, v_col_name);
  CAMLlocal1(v_result);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_grouped_ptr);
  const char *col_name = String_val(v_col_name);

  GArrowSchema *schema = garrow_table_get_schema(gt->table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (col_idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *chunked = garrow_table_get_column_data(gt->table, col_idx);
  if (chunked == NULL) CAMLreturn(Val_none);

  gdouble *means = (gdouble *)calloc(gt->n_groups, sizeof(gdouble));
  gboolean *nulls = (gboolean *)calloc(gt->n_groups, sizeof(gboolean));

  for (int g = 0; g < gt->n_groups; g++) {
    NumericChunkCursor cursor;
    numeric_chunk_cursor_init(&cursor, chunked);
    gdouble sum = 0.0;
    int count = 0;
    for (int r = 0; r < gt->group_sizes[g]; r++) {
      gboolean is_null;
      gdouble val = 0.0;
      if (!get_numeric_value(&cursor, gt->group_row_indices[g][r], &is_null, &val)) {
        numeric_chunk_cursor_destroy(&cursor);
        g_object_unref(chunked);
        free(means);
        free(nulls);
        CAMLreturn(Val_none);
      }
      if (!is_null) {
        sum += val;
        count++;
      }
    }
    numeric_chunk_cursor_destroy(&cursor);
    if (count > 0) {
      means[g] = sum / (gdouble)count;
      nulls[g] = FALSE;
    } else {
      nulls[g] = TRUE;
    }
  }

  g_object_unref(chunked);

  GArrowTable *result = build_aggregation_result(gt, col_name, means, nulls, FALSE);
  free(means);
  free(nulls);

  if (result == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Count aggregation per group.
   Args: grouped_table_ptr
   Returns: Some(result_table_ptr) or None
   Result has key columns + "n" column with group counts. */
CAMLprim value caml_arrow_group_count(value v_grouped_ptr) {
  CAMLparam1(v_grouped_ptr);
  CAMLlocal1(v_result);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_grouped_ptr);

  gdouble *counts = (gdouble *)malloc(sizeof(gdouble) * gt->n_groups);
  gboolean *nulls = (gboolean *)calloc(gt->n_groups, sizeof(gboolean));

  for (int g = 0; g < gt->n_groups; g++) {
    counts[g] = (gdouble)gt->group_sizes[g];
  }

  GArrowTable *result = build_aggregation_result(gt, "n", counts, nulls, TRUE);
  free(counts);
  free(nulls);

  if (result == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

static value
arrow_group_extrema_impl(value v_grouped_ptr, value v_col_name, gboolean want_min)
{
  CAMLparam2(v_grouped_ptr, v_col_name);
  CAMLlocal1(v_result);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_grouped_ptr);
  const char *col_name = String_val(v_col_name);

  GArrowSchema *schema = garrow_table_get_schema(gt->table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (col_idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *chunked = garrow_table_get_column_data(gt->table, col_idx);
  if (chunked == NULL) CAMLreturn(Val_none);

  gdouble *extrema = (gdouble *)calloc(gt->n_groups, sizeof(gdouble));
  gboolean *nulls = (gboolean *)calloc(gt->n_groups, sizeof(gboolean));

  for (int g = 0; g < gt->n_groups; g++) {
    NumericChunkCursor cursor;
    numeric_chunk_cursor_init(&cursor, chunked);
    gboolean has_value = FALSE;
    gdouble best = 0.0;

    for (int r = 0; r < gt->group_sizes[g]; r++) {
      gboolean is_null;
      gdouble val = 0.0;
      if (!get_numeric_value(&cursor, gt->group_row_indices[g][r], &is_null, &val)) {
        numeric_chunk_cursor_destroy(&cursor);
        g_object_unref(chunked);
        free(extrema);
        free(nulls);
        CAMLreturn(Val_none);
      }
      if (!is_null) {
        if (!has_value) {
          best = val;
          has_value = TRUE;
        } else if ((want_min && val < best) || (!want_min && val > best)) {
          best = val;
        }
      }
    }

    numeric_chunk_cursor_destroy(&cursor);
    if (has_value) {
      extrema[g] = best;
      nulls[g] = FALSE;
    } else {
      nulls[g] = TRUE;
    }
  }

  g_object_unref(chunked);

  GArrowTable *result = build_aggregation_result(gt, col_name, extrema, nulls, FALSE);
  free(extrema);
  free(nulls);

  if (result == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Minimum aggregation per group.
   Args: grouped_table_ptr, column_name
   Returns: Some(result_table_ptr) or None */
CAMLprim value caml_arrow_group_min(value v_grouped_ptr, value v_col_name) {
  return arrow_group_extrema_impl(v_grouped_ptr, v_col_name, TRUE);
}

/* Maximum aggregation per group.
   Args: grouped_table_ptr, column_name
   Returns: Some(result_table_ptr) or None */
CAMLprim value caml_arrow_group_max(value v_grouped_ptr, value v_col_name) {
  return arrow_group_extrema_impl(v_grouped_ptr, v_col_name, FALSE);
}

/* Distinct-count aggregation per group.
   Args: grouped_table_ptr, column_name
   Returns: Some(result_table_ptr) or None */
CAMLprim value caml_arrow_group_count_distinct(value v_grouped_ptr, value v_col_name) {
  CAMLparam2(v_grouped_ptr, v_col_name);
  CAMLlocal1(v_result);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_grouped_ptr);
  const char *col_name = String_val(v_col_name);

  GArrowSchema *schema = garrow_table_get_schema(gt->table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (col_idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *chunked = garrow_table_get_column_data(gt->table, col_idx);
  if (chunked == NULL) CAMLreturn(Val_none);

  gdouble *counts = (gdouble *)calloc(gt->n_groups, sizeof(gdouble));
  gboolean *nulls = (gboolean *)calloc(gt->n_groups, sizeof(gboolean));

  for (int g = 0; g < gt->n_groups; g++) {
    GHashTable *seen = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    for (int r = 0; r < gt->group_sizes[g]; r++) {
      gchar *key = NULL;
      if (!get_distinct_key_string(chunked, gt->group_row_indices[g][r], &key)) {
        g_hash_table_destroy(seen);
        g_object_unref(chunked);
        free(counts);
        free(nulls);
        CAMLreturn(Val_none);
      }
      g_hash_table_add(seen, key);
    }
    counts[g] = (gdouble)g_hash_table_size(seen);
    nulls[g] = FALSE;
    g_hash_table_destroy(seen);
  }

  g_object_unref(chunked);

  GArrowTable *result = build_aggregation_result(gt, col_name, counts, nulls, TRUE);
  free(counts);
  free(nulls);

  if (result == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* Multi-aggregate: compute multiple aggregations in a single call.
   Builds key columns only ONCE for all aggregations, avoiding redundant
   key column reconstruction in the single-aggregate path.
   Args: grouped_table_ptr, agg_types (string list), col_names (string list),
         result_names (string list)
   agg_types: "sum", "mean", "count", "min", "max", "count_distinct"
   Returns: Some(result_table_ptr) or None on failure. */
CAMLprim value caml_arrow_group_multi_aggregate(
    value v_grouped_ptr, value v_agg_types, value v_col_names, value v_result_names) {
  CAMLparam4(v_grouped_ptr, v_agg_types, v_col_names, v_result_names);
  CAMLlocal1(v_result);

  GroupedTable *gt = (GroupedTable *)Nativeint_val(v_grouped_ptr);

  /* Count number of aggregations */
  int n_aggs = 0;
  value iter = v_agg_types;
  while (iter != Val_emptylist) { n_aggs++; iter = Field(iter, 1); }
  if (n_aggs == 0) CAMLreturn(Val_none);

  /* Parse agg specs from OCaml lists */
  char **agg_types = (char **)malloc(sizeof(char *) * n_aggs);
  char **col_names = (char **)malloc(sizeof(char *) * n_aggs);
  char **result_names = (char **)malloc(sizeof(char *) * n_aggs);
  if (agg_types == NULL || col_names == NULL || result_names == NULL) {
    free(agg_types); free(col_names); free(result_names);
    CAMLreturn(Val_none);
  }

  iter = v_agg_types;
  value iter2 = v_col_names;
  value iter3 = v_result_names;
  for (int i = 0; i < n_aggs; i++) {
    agg_types[i] = g_strdup(String_val(Field(iter, 0)));
    col_names[i] = g_strdup(String_val(Field(iter2, 0)));
    result_names[i] = g_strdup(String_val(Field(iter3, 0)));
    iter = Field(iter, 1);
    iter2 = Field(iter2, 1);
    iter3 = Field(iter3, 1);
  }

  /* Allocate result arrays for each aggregation */
  gdouble **agg_values = (gdouble **)malloc(sizeof(gdouble *) * n_aggs);
  gboolean **agg_nulls = (gboolean **)malloc(sizeof(gboolean *) * n_aggs);
  gboolean *agg_is_int = (gboolean *)malloc(sizeof(gboolean) * n_aggs);

  for (int a = 0; a < n_aggs; a++) {
    agg_values[a] = (gdouble *)calloc(gt->n_groups, sizeof(gdouble));
    agg_nulls[a] = (gboolean *)calloc(gt->n_groups, sizeof(gboolean));
    agg_is_int[a] = FALSE;
  }

  GArrowSchema *schema = garrow_table_get_schema(gt->table);
  gboolean failed = FALSE;

  /* Process each aggregation */
  for (int a = 0; a < n_aggs && !failed; a++) {
    if (strcmp(agg_types[a], "count") == 0) {
      /* Count: just use group sizes */
      for (int g = 0; g < gt->n_groups; g++) {
        agg_values[a][g] = (gdouble)gt->group_sizes[g];
      }
      agg_is_int[a] = TRUE;

    } else if (strcmp(agg_types[a], "count_distinct") == 0) {
      /* Count distinct: per-group hash table */
      gint col_idx = garrow_schema_get_field_index(schema, col_names[a]);
      if (col_idx < 0) { failed = TRUE; break; }

      GArrowChunkedArray *chunked = garrow_table_get_column_data(gt->table, col_idx);
      if (chunked == NULL) { failed = TRUE; break; }

      for (int g = 0; g < gt->n_groups && !failed; g++) {
        GHashTable *seen = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
        for (int r = 0; r < gt->group_sizes[g]; r++) {
          gchar *key = NULL;
          if (!get_distinct_key_string(chunked, gt->group_row_indices[g][r], &key)) {
            g_hash_table_destroy(seen);
            failed = TRUE;
            break;
          }
          g_hash_table_add(seen, key);
        }
        if (!failed) {
          agg_values[a][g] = (gdouble)g_hash_table_size(seen);
          agg_nulls[a][g] = FALSE;
        }
        g_hash_table_destroy(seen);
      }
      g_object_unref(chunked);
      agg_is_int[a] = TRUE;

    } else {
      /* Numeric aggregations: sum, mean, min, max */
      gint col_idx = garrow_schema_get_field_index(schema, col_names[a]);
      if (col_idx < 0) { failed = TRUE; break; }

      GArrowChunkedArray *chunked = garrow_table_get_column_data(gt->table, col_idx);
      if (chunked == NULL) { failed = TRUE; break; }

      gboolean is_sum  = (strcmp(agg_types[a], "sum") == 0);
      gboolean is_mean = (strcmp(agg_types[a], "mean") == 0);
      gboolean is_min  = (strcmp(agg_types[a], "min") == 0);
      gboolean is_max  = (strcmp(agg_types[a], "max") == 0);

      for (int g = 0; g < gt->n_groups && !failed; g++) {
        NumericChunkCursor cursor;
        numeric_chunk_cursor_init(&cursor, chunked);

        gdouble sum = 0.0;
        int count = 0;
        gboolean has_value = FALSE;
        gdouble best = 0.0;

        for (int r = 0; r < gt->group_sizes[g]; r++) {
          gboolean is_null;
          gdouble val = 0.0;
          if (!get_numeric_value(&cursor, gt->group_row_indices[g][r], &is_null, &val)) {
            numeric_chunk_cursor_destroy(&cursor);
            failed = TRUE;
            break;
          }
          if (!is_null) {
            if (is_sum || is_mean) {
              sum += val;
              count++;
            }
            if (is_min) {
              if (!has_value || val < best) best = val;
              has_value = TRUE;
            }
            if (is_max) {
              if (!has_value || val > best) best = val;
              has_value = TRUE;
            }
          }
        }
        numeric_chunk_cursor_destroy(&cursor);

        if (!failed) {
          if (is_sum) {
            agg_values[a][g] = sum;
            agg_nulls[a][g] = (count == 0);
          } else if (is_mean) {
            if (count > 0) {
              agg_values[a][g] = sum / (gdouble)count;
              agg_nulls[a][g] = FALSE;
            } else {
              agg_nulls[a][g] = TRUE;
            }
          } else if (is_min || is_max) {
            if (has_value) {
              agg_values[a][g] = best;
              agg_nulls[a][g] = FALSE;
            } else {
              agg_nulls[a][g] = TRUE;
            }
          }
        }
      }
      g_object_unref(chunked);
    }
  }

  g_object_unref(schema);

  if (failed) {
    for (int a = 0; a < n_aggs; a++) {
      free(agg_values[a]); free(agg_nulls[a]);
      g_free(agg_types[a]); g_free(col_names[a]); g_free(result_names[a]);
    }
    free(agg_values); free(agg_nulls); free(agg_is_int);
    free(agg_types); free(col_names); free(result_names);
    CAMLreturn(Val_none);
  }

  /* Build result table: key columns (ONCE) + all agg columns */
  GError *error = NULL;
  int ncols = gt->n_keys + n_aggs;
  GList *fields_list = NULL;
  GArrowChunkedArray **columns = (GArrowChunkedArray **)malloc(sizeof(GArrowChunkedArray *) * ncols);

  GArrowSchema *orig_schema = garrow_table_get_schema(gt->table);

  /* Build key columns — same logic as build_aggregation_result but done ONCE */
  for (int k = 0; k < gt->n_keys; k++) {
    gint idx = garrow_schema_get_field_index(orig_schema, gt->key_names[k]);
    GArrowField *orig_field = garrow_schema_get_field(orig_schema, idx);
    GArrowDataType *dtype = garrow_field_get_data_type(orig_field);

    if (GARROW_IS_INT64_DATA_TYPE(dtype) || GARROW_IS_INT32_DATA_TYPE(dtype) ||
        GARROW_IS_INT16_DATA_TYPE(dtype) || GARROW_IS_UINT8_DATA_TYPE(dtype) ||
        GARROW_IS_UINT16_DATA_TYPE(dtype) || GARROW_IS_UINT32_DATA_TYPE(dtype) ||
        GARROW_IS_UINT64_DATA_TYPE(dtype)) {
      GArrowInt64ArrayBuilder *builder = garrow_int64_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (gt->group_key_values[g][k] == NULL) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          gint64 v = g_ascii_strtoll(gt->group_key_values[g][k], NULL, 10);
          garrow_int64_array_builder_append_value(builder, v, &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[k] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);
      /* Preserve original integer type for schema */
      GArrowField *new_field = garrow_field_new(gt->key_names[k], dtype);
      fields_list = g_list_append(fields_list, new_field);
    } else if (GARROW_IS_DOUBLE_DATA_TYPE(dtype)) {
      GArrowDoubleArrayBuilder *builder = garrow_double_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (gt->group_key_values[g][k] == NULL) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          gdouble v = g_ascii_strtod(gt->group_key_values[g][k], NULL);
          garrow_double_array_builder_append_value(builder, v, &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[k] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);
      GArrowField *new_field = garrow_field_new(gt->key_names[k], dtype);
      fields_list = g_list_append(fields_list, new_field);
    } else if (GARROW_IS_DICTIONARY_DATA_TYPE(dtype)) {
      /* Dictionary (factor) key column: rebuild a dictionary array so the
         result preserves factor levels and ordered-ness. */
      build_dict_key_column(gt, k, idx, dtype, &columns[k]);
      GArrowField *new_field = garrow_field_new(gt->key_names[k], dtype);
      fields_list = g_list_append(fields_list, new_field);
    } else {
      /* Default to string for key columns */
      GArrowStringArrayBuilder *builder = garrow_string_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (gt->group_key_values[g][k] == NULL) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          garrow_string_array_builder_append_string(builder, gt->group_key_values[g][k], &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[k] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);
      GArrowField *new_field = garrow_field_new(gt->key_names[k], dtype);
      fields_list = g_list_append(fields_list, new_field);
    }
    g_object_unref(orig_field);
  }
  g_object_unref(orig_schema);

  /* Build aggregation columns */
  for (int a = 0; a < n_aggs; a++) {
    int col_idx = gt->n_keys + a;
    if (agg_is_int[a]) {
      GArrowInt64ArrayBuilder *builder = garrow_int64_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (agg_nulls[a][g]) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          garrow_int64_array_builder_append_value(builder, (gint64)agg_values[a][g], &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[col_idx] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);

      GArrowInt64DataType *int_type = garrow_int64_data_type_new();
      GArrowField *field = garrow_field_new(result_names[a], GARROW_DATA_TYPE(int_type));
      fields_list = g_list_append(fields_list, field);
      g_object_unref(int_type);
    } else {
      GArrowDoubleArrayBuilder *builder = garrow_double_array_builder_new();
      for (int g = 0; g < gt->n_groups; g++) {
        if (agg_nulls[a][g]) {
          garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
        } else {
          garrow_double_array_builder_append_value(builder, agg_values[a][g], &error);
        }
        if (error) { g_error_free(error); error = NULL; }
      }
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      GList *chunk_list = g_list_append(NULL, arr);
      columns[col_idx] = garrow_chunked_array_new(chunk_list, &error);
      g_list_free_full(chunk_list, g_object_unref);
      g_object_unref(builder);

      GArrowDoubleDataType *double_type = garrow_double_data_type_new();
      GArrowField *field = garrow_field_new(result_names[a], GARROW_DATA_TYPE(double_type));
      fields_list = g_list_append(fields_list, field);
      g_object_unref(double_type);
    }
  }

  /* Assemble result table */
  GArrowSchema *result_schema = garrow_schema_new(fields_list);
  GArrowTable *result = garrow_table_new_chunked_arrays(result_schema, columns, ncols, &error);

  g_list_free_full(fields_list, g_object_unref);
  for (int i = 0; i < ncols; i++) {
    if (columns[i]) g_object_unref(columns[i]);
  }
  free(columns);
  g_object_unref(result_schema);

  /* Cleanup */
  for (int a = 0; a < n_aggs; a++) {
    free(agg_values[a]); free(agg_nulls[a]);
    g_free(agg_types[a]); g_free(col_names[a]); g_free(result_names[a]);
  }
  free(agg_values); free(agg_nulls); free(agg_is_int);
  free(agg_types); free(col_names); free(result_names);

  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* ===================================================================== */
/* Zero-Copy Buffer Access (Phase 4)                                     */
/* ===================================================================== */

/* Get the raw data buffer pointer and size from an Arrow array.
   Args: array_ptr (nativeint — GArrowArray*)
   Returns: Some (pointer, length) or None if buffer is unavailable.
   The pointer is to the raw value data buffer of the array.
   SAFETY: The returned pointer is valid only as long as the parent
   GArrowArray (and its parent GArrowTable) is alive. The GArrowBuffer
   wrapper is unreffed here, but the data is owned by the array. */
CAMLprim value caml_arrow_array_get_buffer_ptr(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal2(v_result, v_tuple);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  /* Cast to GArrowPrimitiveArray to access the data buffer.
     Int64Array and DoubleArray both inherit from PrimitiveArray. */
  if (!GARROW_IS_PRIMITIVE_ARRAY(array)) {
    CAMLreturn(Val_none);
  }
  GArrowBuffer *buffer =
    garrow_primitive_array_get_data_buffer(GARROW_PRIMITIVE_ARRAY(array));

  if (buffer == NULL) {
    CAMLreturn(Val_none);
  }

  GBytes *bytes = garrow_buffer_get_data(buffer);
  gsize size = 0;
  const guint8 *data = (const guint8 *)g_bytes_get_data(bytes, &size);

  /* Return Some (pointer, length) */
  v_tuple = caml_alloc(2, 0);
  Store_field(v_tuple, 0, caml_copy_nativeint((intnat)data));
  Store_field(v_tuple, 1, Val_long(size));

  v_result = caml_alloc(1, 0); /* Some(...) */
  Store_field(v_result, 0, v_tuple);

  /* Safe to unref: the GArrowBuffer and GBytes are wrappers; the actual
     data is owned by the GArrowArray, which remains alive via the
     OCaml-side GC finalizer on the parent table. */
  g_bytes_unref(bytes);
  g_object_unref(buffer);
  CAMLreturn(v_result);
}

/* Create a zero-copy Float64 Bigarray from an Arrow array.
   Args: array_ptr (nativeint — GArrowArray*)
   Returns: Some (float, float64_elt, c_layout) Array1.t or None.
   Handles buffer access internally — no raw pointers are exposed.
   The Bigarray does NOT own the memory (CAML_BA_EXTERNAL).
   Caller must keep the parent GArrowTable alive. */
CAMLprim value caml_arrow_float64_array_to_bigarray(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal1(v_result);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  /* Cast to GArrowPrimitiveArray to access the data buffer.
     DoubleArray inherits from PrimitiveArray. */
  if (!GARROW_IS_PRIMITIVE_ARRAY(array)) {
    CAMLreturn(Val_none);
  }
  GArrowBuffer *buffer =
    garrow_primitive_array_get_data_buffer(GARROW_PRIMITIVE_ARRAY(array));

  if (buffer == NULL) {
    CAMLreturn(Val_none);
  }

  GBytes *bytes = garrow_buffer_get_data(buffer);
  gsize size = 0;
  const guint8 *data = (const guint8 *)g_bytes_get_data(bytes, &size);
  gint64 length = garrow_array_get_length(array);
  /* Guard against overflow in (gsize)length * sizeof(double) and against
     length exceeding the max OCaml Bigarray dimension (intnat). */
  if (length < 0 ||
      (gsize)length > G_MAXSIZE / sizeof(double) ||
      length > (gint64)CAML_INTNAT_MAX) {
    g_bytes_unref(bytes);
    g_object_unref(buffer);
    CAMLreturn(Val_none);
  }
  gsize expected = (gsize)length * sizeof(double);
  if (size < expected) {
    g_bytes_unref(bytes);
    g_object_unref(buffer);
    CAMLreturn(Val_none);
  }
  intnat n_elements = (intnat)length;
  intnat dims[1] = { n_elements };

  value ba = caml_ba_alloc(
    CAML_BA_FLOAT64 | CAML_BA_C_LAYOUT | CAML_BA_EXTERNAL,
    1, (void *)data, dims);

  /* Safe to unref the wrappers; data owned by the array */
  g_bytes_unref(bytes);
  g_object_unref(buffer);

  v_result = caml_alloc(1, 0); /* Some(...) */
  Store_field(v_result, 0, ba);
  CAMLreturn(v_result);
}

/* Create a zero-copy Int64 Bigarray from an Arrow array.
   Args: array_ptr (nativeint — GArrowArray*)
   Returns: Some (int64, int64_elt, c_layout) Array1.t or None.
   Handles buffer access internally — no raw pointers are exposed.
   The Bigarray does NOT own the memory (CAML_BA_EXTERNAL).
   Caller must keep the parent GArrowTable alive. */
CAMLprim value caml_arrow_int64_array_to_bigarray(value v_array_ptr) {
  CAMLparam1(v_array_ptr);
  CAMLlocal1(v_result);

  GArrowArray *array = (GArrowArray *)Nativeint_val(v_array_ptr);
  /* Cast to GArrowPrimitiveArray to access the data buffer.
     Int64Array inherits from PrimitiveArray. */
  if (!GARROW_IS_PRIMITIVE_ARRAY(array)) {
    CAMLreturn(Val_none);
  }
  GArrowBuffer *buffer =
    garrow_primitive_array_get_data_buffer(GARROW_PRIMITIVE_ARRAY(array));

  if (buffer == NULL) {
    CAMLreturn(Val_none);
  }

  GBytes *bytes = garrow_buffer_get_data(buffer);
  gsize size = 0;
  const guint8 *data = (const guint8 *)g_bytes_get_data(bytes, &size);
  gint64 length = garrow_array_get_length(array);
  /* Guard against overflow in (gsize)length * sizeof(gint64) and against
     length exceeding the max OCaml Bigarray dimension (intnat). */
  if (length < 0 ||
      (gsize)length > G_MAXSIZE / sizeof(gint64) ||
      length > (gint64)CAML_INTNAT_MAX) {
    g_bytes_unref(bytes);
    g_object_unref(buffer);
    CAMLreturn(Val_none);
  }
  gsize expected = (gsize)length * sizeof(gint64);
  if (size < expected) {
    g_bytes_unref(bytes);
    g_object_unref(buffer);
    CAMLreturn(Val_none);
  }
  intnat n_elements = (intnat)length;
  intnat dims[1] = { n_elements };

  value ba = caml_ba_alloc(
    CAML_BA_INT64 | CAML_BA_C_LAYOUT | CAML_BA_EXTERNAL,
    1, (void *)data, dims);

  /* Safe to unref the wrappers; data owned by the array */
  g_bytes_unref(bytes);
  g_object_unref(buffer);

  v_result = caml_alloc(1, 0); /* Some(...) */
  Store_field(v_result, 0, ba);
  CAMLreturn(v_result);
}

/* ===================================================================== */
/* Unary Math Operations (Phase 5 — Week 1)                              */
/* ===================================================================== */

/* Helper: apply a unary math operation element-by-element on a numeric column.
   op_code: 0=sqrt, 1=abs, 2=log, 3=exp.
   Returns a new GArrowChunkedArray* with the results, or NULL on failure. */
static GArrowChunkedArray *
apply_unary_math_op(GArrowChunkedArray *chunked, int op_code)
{
  GError *error = NULL;
  guint n_chunks = garrow_chunked_array_get_n_chunks(chunked);

  GList *result_chunks = NULL;
  gboolean ok = TRUE;

  for (guint c = 0; c < n_chunks && ok; c++) {
    GArrowArray *chunk = garrow_chunked_array_get_chunk(chunked, c);
    gint64 length = garrow_array_get_length(chunk);

    GArrowDoubleArrayBuilder *builder = garrow_double_array_builder_new();

    for (gint64 i = 0; i < length; i++) {
      if (garrow_array_is_null(chunk, i)) {
        garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
      } else {
        gdouble val;
        if (GARROW_IS_DOUBLE_ARRAY(chunk)) {
          val = garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), i);
        } else if (GARROW_IS_INT64_ARRAY(chunk)) {
          val = (gdouble)garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), i);
        } else if (GARROW_IS_INT32_ARRAY(chunk)) {
          val = (gdouble)garrow_int32_array_get_value(GARROW_INT32_ARRAY(chunk), i);
        } else if (GARROW_IS_INT16_ARRAY(chunk)) {
          val = (gdouble)garrow_int16_array_get_value(GARROW_INT16_ARRAY(chunk), i);
        } else if (GARROW_IS_INT8_ARRAY(chunk)) {
          val = (gdouble)garrow_int8_array_get_value(GARROW_INT8_ARRAY(chunk), i);
        } else if (GARROW_IS_UINT64_ARRAY(chunk)) {
          val = (gdouble)garrow_uint64_array_get_value(GARROW_UINT64_ARRAY(chunk), i);
        } else if (GARROW_IS_UINT32_ARRAY(chunk)) {
          val = (gdouble)garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(chunk), i);
        } else if (GARROW_IS_UINT16_ARRAY(chunk)) {
          val = (gdouble)garrow_uint16_array_get_value(GARROW_UINT16_ARRAY(chunk), i);
        } else if (GARROW_IS_UINT8_ARRAY(chunk)) {
          val = (gdouble)garrow_uint8_array_get_value(GARROW_UINT8_ARRAY(chunk), i);
        } else if (GARROW_IS_FLOAT_ARRAY(chunk)) {
          val = (gdouble)garrow_float_array_get_value(GARROW_FLOAT_ARRAY(chunk), i);
        } else {
          ok = FALSE;
          break;
        }

        gdouble result;
        switch (op_code) {
          case 0: result = sqrt(val); break;
          case 1: result = fabs(val); break;
          case 2: result = log(val); break;
          case 3: result = exp(val); break;
          default: result = val; break;
        }

        garrow_double_array_builder_append_value(builder, result, &error);
      }
      if (error) { ok = FALSE; break; }
    }

    if (ok) {
      GArrowArray *result_array =
          garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      if (result_array) {
        result_chunks = g_list_append(result_chunks, result_array);
      } else {
        ok = FALSE;
      }
    }
    g_object_unref(builder);
    g_object_unref(chunk);
  }

  if (!ok || result_chunks == NULL) {
    g_list_free_full(result_chunks, g_object_unref);
    if (error) g_error_free(error);
    return NULL;
  }

  GArrowChunkedArray *result =
      garrow_chunked_array_new(result_chunks, &error);
  g_list_free_full(result_chunks, g_object_unref);

  if (result == NULL && error) g_error_free(error);
  return result;
}

/* Generic unary math operation: table_ptr, column_name, op_code.
   Returns Some(new_table_ptr) or None. */
static value arrow_unary_math_impl(value v_ptr, value v_col_name, int op_code) {
  CAMLparam2(v_ptr, v_col_name);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *col = garrow_table_get_column_data(table, idx);
  if (col == NULL) CAMLreturn(Val_none);

  GArrowChunkedArray *result_col = apply_unary_math_op(col, op_code);
  g_object_unref(col);

  if (result_col == NULL) CAMLreturn(Val_none);

  GArrowTable *new_table = rebuild_table_with_column(table, (guint)idx, result_col);
  g_object_unref(result_col);

  if (new_table == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)new_table));
  CAMLreturn(v_result);
}

/* sqrt: Apply sqrt to every element of a named column */
CAMLprim value caml_arrow_compute_sqrt_column(value v_ptr, value v_col_name) {
  return arrow_unary_math_impl(v_ptr, v_col_name, 0);
}

/* abs: Apply fabs to every element of a named column */
CAMLprim value caml_arrow_compute_abs_column(value v_ptr, value v_col_name) {
  return arrow_unary_math_impl(v_ptr, v_col_name, 1);
}

/* log: Apply natural log to every element of a named column */
CAMLprim value caml_arrow_compute_log_column(value v_ptr, value v_col_name) {
  return arrow_unary_math_impl(v_ptr, v_col_name, 2);
}

/* exp: Apply exp to every element of a named column */
CAMLprim value caml_arrow_compute_exp_column(value v_ptr, value v_col_name) {
  return arrow_unary_math_impl(v_ptr, v_col_name, 3);
}

/* pow: Raise every element of a named column to a scalar power.
   Args: table_ptr, column_name, exponent
   Returns: Some(new_table_ptr) or None */
CAMLprim value caml_arrow_compute_pow_column(value v_ptr, value v_col_name, value v_exp) {
  CAMLparam3(v_ptr, v_col_name, v_exp);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);
  double exponent = Double_val(v_exp);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *col = garrow_table_get_column_data(table, idx);
  if (col == NULL) CAMLreturn(Val_none);

  /* Apply pow element-by-element */
  GError *error = NULL;
  guint n_chunks = garrow_chunked_array_get_n_chunks(col);
  GList *result_chunks = NULL;
  gboolean ok = TRUE;

  for (guint c = 0; c < n_chunks && ok; c++) {
    GArrowArray *chunk = garrow_chunked_array_get_chunk(col, c);
    gint64 length = garrow_array_get_length(chunk);
    GArrowDoubleArrayBuilder *builder = garrow_double_array_builder_new();

    for (gint64 i = 0; i < length; i++) {
      if (garrow_array_is_null(chunk, i)) {
        garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(builder), &error);
      } else {
        gdouble val;
        if (GARROW_IS_DOUBLE_ARRAY(chunk)) {
          val = garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), i);
        } else if (GARROW_IS_INT64_ARRAY(chunk)) {
          val = (gdouble)garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), i);
        } else { ok = FALSE; break; }

        garrow_double_array_builder_append_value(builder, pow(val, exponent), &error);
      }
      if (error) { ok = FALSE; break; }
    }

    if (ok) {
      GArrowArray *arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(builder), &error);
      if (arr) result_chunks = g_list_append(result_chunks, arr);
      else ok = FALSE;
    }
    g_object_unref(builder);
    g_object_unref(chunk);
  }

  g_object_unref(col);

  if (!ok || result_chunks == NULL) {
    g_list_free_full(result_chunks, g_object_unref);
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowChunkedArray *result_col = garrow_chunked_array_new(result_chunks, &error);
  g_list_free_full(result_chunks, g_object_unref);

  if (result_col == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowTable *new_table = rebuild_table_with_column(table, (guint)idx, result_col);
  g_object_unref(result_col);

  if (new_table == NULL) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)new_table));
  CAMLreturn(v_result);
}

/* ===================================================================== */
/* Column-Level Aggregations                                             */
/* ===================================================================== */

/* Generic column aggregation: table_ptr, column_name.
   agg_code: 0=sum, 1=mean, 2=min, 3=max.
   Returns Some(float) or None.
   Iterates chunks sequentially for O(n) instead of O(n*c) access. */
static value arrow_column_agg_impl(value v_ptr, value v_col_name, int agg_code) {
  CAMLparam2(v_ptr, v_col_name);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *col = garrow_table_get_column_data(table, idx);
  if (col == NULL) CAMLreturn(Val_none);

  gdouble result = 0.0;
  int count = 0;
  gboolean initialized = FALSE;

  /* Iterate chunks sequentially — O(n) total instead of O(n*c) */
  guint n_chunks = garrow_chunked_array_get_n_chunks(col);
  for (guint c = 0; c < n_chunks; c++) {
    GArrowArray *chunk = garrow_chunked_array_get_chunk(col, c);
    gint64 chunk_len = garrow_array_get_length(chunk);

    /* Verify chunk type is numeric before iterating */
    gboolean is_double = GARROW_IS_DOUBLE_ARRAY(chunk);
    gboolean is_int64 = GARROW_IS_INT64_ARRAY(chunk);
    if (!is_double && !is_int64) {
      g_object_unref(chunk);
      continue; /* Skip non-numeric chunks */
    }

    for (gint64 i = 0; i < chunk_len; i++) {
      if (garrow_array_is_null(chunk, i)) continue;

      gdouble val;
      if (is_double) {
        val = garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), i);
      } else {
        val = (gdouble)garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), i);
      }

      switch (agg_code) {
        case 0: /* sum */
          result += val;
          break;
        case 1: /* mean */
          result += val;
          count++;
          break;
        case 2: /* min */
          if (!initialized || val < result) result = val;
          break;
        case 3: /* max */
          if (!initialized || val > result) result = val;
          break;
      }
      initialized = TRUE;
    }
    g_object_unref(chunk);
  }
  g_object_unref(col);

  if (!initialized) CAMLreturn(Val_none);
  if (agg_code == 1 && count > 0) result = result / (gdouble)count;
  if (agg_code == 1 && count == 0) CAMLreturn(Val_none);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_double(result));
  CAMLreturn(v_result);
}

CAMLprim value caml_arrow_compute_sum_column(value v_ptr, value v_col_name) {
  return arrow_column_agg_impl(v_ptr, v_col_name, 0);
}

CAMLprim value caml_arrow_compute_mean_column(value v_ptr, value v_col_name) {
  return arrow_column_agg_impl(v_ptr, v_col_name, 1);
}

CAMLprim value caml_arrow_compute_min_column(value v_ptr, value v_col_name) {
  return arrow_column_agg_impl(v_ptr, v_col_name, 2);
}

CAMLprim value caml_arrow_compute_max_column(value v_ptr, value v_col_name) {
  return arrow_column_agg_impl(v_ptr, v_col_name, 3);
}

/* ===================================================================== */
/* Comparison Operations (Phase 5 — Week 1)                              */
/* ===================================================================== */

/* Compare each element of a named numeric column to a scalar.
   op_code: 0=eq, 1=lt, 2=gt, 3=le, 4=ge.
   Returns Some(bool_array) or None. */
CAMLprim value caml_arrow_compute_compare_scalar(value v_ptr, value v_col_name,
                                                  value v_scalar, value v_op_code) {
  CAMLparam4(v_ptr, v_col_name, v_scalar, v_op_code);
  CAMLlocal2(v_result, v_arr);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);
  double scalar_val = Double_val(v_scalar);
  int op_code = Int_val(v_op_code);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *col = garrow_table_get_column_data(table, idx);
  if (col == NULL) CAMLreturn(Val_none);

  gint64 nrows = garrow_chunked_array_get_n_rows(col);
  v_arr = caml_alloc(nrows, 0);

  gint64 arr_idx = 0;
  guint n_chunks = garrow_chunked_array_get_n_chunks(col);
  for (guint c = 0; c < n_chunks; c++) {
    GArrowArray *chunk = garrow_chunked_array_get_chunk(col, c);
    gint64 chunk_len = garrow_array_get_length(chunk);

    for (gint64 i = 0; i < chunk_len; i++) {
      gboolean cmp_result = FALSE;
      if (!garrow_array_is_null(chunk, i)) {
        gdouble val = 0.0;
        if (GARROW_IS_DOUBLE_ARRAY(chunk)) {
          val = garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), i);
        } else if (GARROW_IS_INT64_ARRAY(chunk)) {
          val = (gdouble)garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), i);
        }
        switch (op_code) {
          case 0: cmp_result = (val == scalar_val); break;
          case 1: cmp_result = (val < scalar_val); break;
          case 2: cmp_result = (val > scalar_val); break;
          case 3: cmp_result = (val <= scalar_val); break;
          case 4: cmp_result = (val >= scalar_val); break;
          default: cmp_result = FALSE; break;
        }
      }
      Store_field(v_arr, arr_idx, Val_bool(cmp_result));
      arr_idx++;
    }
    g_object_unref(chunk);
  }

  g_object_unref(col);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, v_arr);
  CAMLreturn(v_result);
}

/* Read a named column's null bitmap as an OCaml bool-array option.
   At the OCaml level this returns Some(mask) where true means null/NA. */
CAMLprim value caml_arrow_column_null_mask(value v_ptr, value v_col_name) {
  CAMLparam2(v_ptr, v_col_name);
  CAMLlocal2(v_result, v_arr);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col_name);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);

  if (idx < 0) CAMLreturn(Val_none);

  GArrowChunkedArray *col = garrow_table_get_column_data(table, idx);
  if (col == NULL) CAMLreturn(Val_none);

  gint64 nrows = garrow_chunked_array_get_n_rows(col);
  v_arr = caml_alloc(nrows, 0);

  gint64 arr_idx = 0;
  guint n_chunks = garrow_chunked_array_get_n_chunks(col);
  for (guint c = 0; c < n_chunks; c++) {
    GArrowArray *chunk = garrow_chunked_array_get_chunk(col, c);
    gint64 chunk_len = garrow_array_get_length(chunk);

    for (gint64 i = 0; i < chunk_len; i++) {
      Store_field(v_arr, arr_idx, Val_bool(garrow_array_is_null(chunk, i)));
      arr_idx++;
    }
    g_object_unref(chunk);
  }

  g_object_unref(col);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, v_arr);
  CAMLreturn(v_result);
}

/* ===================================================================== */
/* IPC Read/Write                                                       */
/* ===================================================================== */

/* Read Arrow table from IPC file */
CAMLprim value caml_arrow_read_ipc(value v_path) {
  CAMLparam1(v_path);
  CAMLlocal1(v_result);

  const char *path = String_val(v_path);
  GError *error = NULL;

  GArrowMemoryMappedInputStream *input =
    garrow_memory_mapped_input_stream_new(path, &error);
  if (input == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  /* Feather V2 IS Arrow IPC File format */
  GArrowFeatherFileReader *reader =
    garrow_feather_file_reader_new(GARROW_SEEKABLE_INPUT_STREAM(input), &error);
  if (reader == NULL) {
    g_object_unref(input);
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowTable *table = garrow_feather_file_reader_read(reader, &error);
  g_object_unref(reader);
  g_object_unref(input);

  if (table == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  /* Wrap as Some(nativeint) */
  v_result = caml_alloc(1, 0);  /* Some(...) */
  Store_field(v_result, 0, caml_copy_nativeint((intnat)table));
  CAMLreturn(v_result);
}

/* Read Arrow table from IPC stream */
CAMLprim value caml_arrow_read_ipc_stream(value v_path) {
  CAMLparam1(v_path);
  CAMLlocal2(v_result, v_ptr);

  const char *path = String_val(v_path);
  GError *error = NULL;

  GArrowMemoryMappedInputStream *input =
    garrow_memory_mapped_input_stream_new(path, &error);
  if (input == NULL) {
    if (error) {
      g_warning("arrow_read_ipc_stream(%s): %s", path, error->message);
      g_error_free(error);
    }
    CAMLreturn(Val_none);
  }

  GArrowRecordBatchStreamReader *reader =
    garrow_record_batch_stream_reader_new(GARROW_INPUT_STREAM(input), &error);
  if (reader == NULL) {
    g_object_unref(input);
    if (error) {
      g_warning("arrow_read_ipc_stream(%s): %s", path, error->message);
      g_error_free(error);
    }
    CAMLreturn(Val_none);
  }

  GArrowTable *table =
    garrow_record_batch_reader_read_all(GARROW_RECORD_BATCH_READER(reader), &error);
  g_object_unref(reader);
  g_object_unref(input);

  if (table == NULL) {
    if (error) {
      g_warning("arrow_read_ipc_stream(%s): %s", path, error->message);
      g_error_free(error);
    }
    CAMLreturn(Val_none);
  }

  v_ptr = caml_copy_nativeint((intnat)table);
  v_result = caml_alloc(1, 0);  /* Some(...) */
  Store_field(v_result, 0, v_ptr);
  CAMLreturn(v_result);
}

/* Write Arrow table to IPC stream */
CAMLprim value caml_arrow_write_ipc_stream(value v_ptr, value v_path) {
  CAMLparam2(v_ptr, v_path);
  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *path = String_val(v_path);
  GError *error = NULL;

  GArrowFileOutputStream *output =
    garrow_file_output_stream_new(path, FALSE, &error);
  if (output == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_bool(FALSE));
  }

  GArrowSchema *schema = garrow_table_get_schema(table);
  GArrowRecordBatchStreamWriter *writer =
    garrow_record_batch_stream_writer_new(GARROW_OUTPUT_STREAM(output), schema, &error);
  g_object_unref(schema);
  if (writer == NULL) {
    g_object_unref(output);
    if (error) g_error_free(error);
    CAMLreturn(Val_bool(FALSE));
  }

  gboolean ok = garrow_record_batch_writer_write_table(GARROW_RECORD_BATCH_WRITER(writer), table, &error);
  garrow_record_batch_writer_close(GARROW_RECORD_BATCH_WRITER(writer), NULL);
  g_object_unref(writer);
  g_object_unref(output);

  if (!ok && error) g_error_free(error);
  CAMLreturn(Val_bool(ok));
}

/* Write Arrow table to IPC file */
CAMLprim value caml_arrow_write_ipc(value v_ptr, value v_path) {
  CAMLparam2(v_ptr, v_path);
  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *path = String_val(v_path);
  GError *error = NULL;

  GArrowFileOutputStream *output =
    garrow_file_output_stream_new(path, FALSE, &error);
  if (output == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_bool(FALSE));
  }

  GArrowSchema *schema = garrow_table_get_schema(table);
  GArrowRecordBatchFileWriter *writer =
    garrow_record_batch_file_writer_new(GARROW_OUTPUT_STREAM(output), schema, &error);
  g_object_unref(schema);

  if (writer == NULL) {
    g_object_unref(output);
    if (error) g_error_free(error);
    CAMLreturn(Val_bool(FALSE));
  }

  gboolean ok = garrow_record_batch_writer_write_table(GARROW_RECORD_BATCH_WRITER(writer), table, &error);
  garrow_record_batch_writer_close(GARROW_RECORD_BATCH_WRITER(writer), NULL);
  g_object_unref(writer);
  g_object_unref(output);

  if (!ok && error) g_error_free(error);
  CAMLreturn(Val_bool(ok));
}

/* Write Arrow table to Parquet file */
CAMLprim value caml_arrow_write_parquet(value v_ptr, value v_path) {
  CAMLparam2(v_ptr, v_path);
  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *path = String_val(v_path);
  GError *error = NULL;

  GArrowSchema *schema = garrow_table_get_schema(table);

  GParquetArrowFileWriter *writer =
    gparquet_arrow_file_writer_new_path(schema, path, NULL, &error);
  if (writer == NULL) {
    g_object_unref(schema);
    if (error) {
      fprintf(stderr, "gparquet_arrow_file_writer_new_path failed: %s\n", error->message);
      g_error_free(error);
    } else {
      fprintf(stderr, "gparquet_arrow_file_writer_new_path failed: unknown error\n");
    }
    CAMLreturn(Val_bool(FALSE));
  }

  gboolean ok = gparquet_arrow_file_writer_write_table(writer, table, 65536, &error);
  gparquet_arrow_file_writer_close(writer, NULL);
  g_object_unref(writer);
  g_object_unref(schema);

  if (!ok) {
    if (error) {
      fprintf(stderr, "gparquet_arrow_file_writer_write_table failed: %s\n", error->message);
      g_error_free(error);
    } else {
      fprintf(stderr, "gparquet_arrow_file_writer_write_table failed: unknown error\n");
    }
  }
  CAMLreturn(Val_bool(ok));
}

/* Create a native Arrow table from a list of (name, type_tag, timezone, array)
   tuples.
   type_tag: 0=Int64, 1=Float64, 2=Boolean, 3=String, 4=Dictionary,
             5=List, 6=Null, 7=Date, 8=Timestamp.
   array is an OCaml option array (None = null, Some x = value). */
CAMLprim value caml_arrow_table_new(value v_cols) {
  CAMLparam1(v_cols);
  CAMLlocal4(v_iter, v_col, v_arr, v_res);
  GError *error = NULL;

  GList *fields = NULL;
  GList *columns = NULL;
  
  v_iter = v_cols;
  while (v_iter != Val_emptylist) {
    v_col = Field(v_iter, 0);
    const char *name = String_val(Field(v_col, 0));
    int type_tag = Int_val(Field(v_col, 1));
    value v_time_zone = Field(v_col, 2);
    v_arr = Field(v_col, 3);
    int n_rows = Wosize_val(v_arr);
    
    GArrowDataType *dtype = NULL;
    GArrowArrayBuilder *builder = NULL;

    switch (type_tag) {
      case 0: // Int64
        dtype = (GArrowDataType *)garrow_int64_data_type_new();
        builder = (GArrowArrayBuilder *)garrow_int64_array_builder_new();
        for (int i = 0; i < n_rows; i++) {
          value v_opt = Field(v_arr, i);
          if (Is_block(v_opt)) { // Some(x)
            garrow_int64_array_builder_append_value(GARROW_INT64_ARRAY_BUILDER(builder), Long_val(Field(v_opt, 0)), &error);
          } else {
            garrow_array_builder_append_null(builder, &error);
          }
          if (error) break;
        }
        break;
      case 1: // Float64
        dtype = (GArrowDataType *)garrow_double_data_type_new();
        builder = (GArrowArrayBuilder *)garrow_double_array_builder_new();
        for (int i = 0; i < n_rows; i++) {
          value v_opt = Field(v_arr, i);
          if (Is_block(v_opt)) {
            garrow_double_array_builder_append_value(GARROW_DOUBLE_ARRAY_BUILDER(builder), Double_val(Field(v_opt, 0)), &error);
          } else {
            garrow_array_builder_append_null(builder, &error);
          }
          if (error) break;
        }
        break;
      case 2: // Boolean
        dtype = (GArrowDataType *)garrow_boolean_data_type_new();
        builder = (GArrowArrayBuilder *)garrow_boolean_array_builder_new();
        for (int i = 0; i < n_rows; i++) {
          value v_opt = Field(v_arr, i);
          if (Is_block(v_opt)) {
            garrow_boolean_array_builder_append_value(GARROW_BOOLEAN_ARRAY_BUILDER(builder), Bool_val(Field(v_opt, 0)), &error);
          } else {
            garrow_array_builder_append_null(builder, &error);
          }
          if (error) break;
        }
        break;
      case 3: // String
        dtype = (GArrowDataType *)garrow_string_data_type_new();
        builder = (GArrowArrayBuilder *)garrow_string_array_builder_new();
        for (int i = 0; i < n_rows; i++) {
          value v_opt = Field(v_arr, i);
          if (Is_block(v_opt)) {
            garrow_string_array_builder_append_string(GARROW_STRING_ARRAY_BUILDER(builder), String_val(Field(v_opt, 0)), &error);
          } else {
            garrow_array_builder_append_null(builder, &error);
          }
          if (error) break;
        }
        break;
      case 4: { // Dictionary (Factor)
        /* v_arr is a tuple: (int option array, string list, bool)
           Field 0 = indices (int option array)
           Field 1 = levels (string list)
           Field 2 = ordered (bool — encoded in Arrow DictionaryDataType) */
        value v_dict_indices = Field(v_arr, 0);
        value v_dict_levels = Field(v_arr, 1);
        gboolean dict_ordered = Bool_val(Field(v_arr, 2));
        int n_indices = Wosize_val(v_dict_indices);

        /* Build the dictionary (levels) as a GArrowStringArray */
        GArrowStringArrayBuilder *dict_builder = garrow_string_array_builder_new();
        value v_level_iter = v_dict_levels;
        while (v_level_iter != Val_emptylist) {
          value v_head = Field(v_level_iter, 0);
          garrow_string_array_builder_append_string(dict_builder, String_val(v_head), &error);
          if (error) break;
          v_level_iter = Field(v_level_iter, 1);
        }
        if (error) {
          g_object_unref(dict_builder);
          break;
        }
        GArrowArray *dict_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(dict_builder), &error);
        g_object_unref(dict_builder);
        if (error || dict_arr == NULL) {
          if (dict_arr) g_object_unref(dict_arr);
          break;
        }

        /* Build the indices as a GArrowInt32Array */
        GArrowInt32ArrayBuilder *idx_builder = garrow_int32_array_builder_new();
        for (int i = 0; i < n_indices; i++) {
          value v_opt = Field(v_dict_indices, i);
          if (Is_block(v_opt)) { /* Some(idx) */
            garrow_int32_array_builder_append_value(idx_builder, (gint32)Long_val(Field(v_opt, 0)), &error);
          } else {
            garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(idx_builder), &error);
          }
          if (error) break;
        }
        if (error) {
          g_object_unref(idx_builder);
          g_object_unref(dict_arr);
          break;
        }
        GArrowArray *idx_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(idx_builder), &error);
        g_object_unref(idx_builder);
        if (error || idx_arr == NULL) {
          if (idx_arr) g_object_unref(idx_arr);
          g_object_unref(dict_arr);
          break;
        }

        /* Create Dictionary data type and array — pass ordered flag from OCaml */
        GArrowDataType *idx_dtype = (GArrowDataType *)garrow_int32_data_type_new();
        GArrowDataType *val_dtype = (GArrowDataType *)garrow_string_data_type_new();
        dtype = (GArrowDataType *)garrow_dictionary_data_type_new(idx_dtype, val_dtype, dict_ordered);
        g_object_unref(idx_dtype);
        g_object_unref(val_dtype);

        GArrowDictionaryArray *dict_array_obj = garrow_dictionary_array_new(
          dtype, idx_arr, dict_arr, &error);
        g_object_unref(idx_arr);
        g_object_unref(dict_arr);

        if (error || dict_array_obj == NULL) {
          if (dict_array_obj) g_object_unref(dict_array_obj);
          break;
        }

        /* Wrap in chunked array and add to field/column lists directly */
        GList *chunks = g_list_append(NULL, dict_array_obj);
        GArrowChunkedArray *chunked = garrow_chunked_array_new(chunks, &error);
        g_list_free(chunks);
        g_object_unref(dict_array_obj);

        if (error || chunked == NULL) {
          if (chunked) g_object_unref(chunked);
          break;
        }

        GArrowField *field = garrow_field_new(name, dtype);
        fields = g_list_append(fields, field);
        columns = g_list_append(columns, chunked);
        g_object_unref(dtype);
        dtype = NULL;
        break;
      }
      case 5: { // List of Structs (ListColumn — nested DataFrames)
        /* v_arr is a tuple:
            Field 0 = offsets (int array, length = n_list_rows+1)
            Field 1 = present (bool array, length = n_list_rows, true=valid)
            Field 2 = sub_columns ((string * int * string option * data) list) */
        value v_offsets = Field(v_arr, 0);
        value v_present = Field(v_arr, 1);
        value v_sub_cols_list = Field(v_arr, 2);
        const int arrow_dictionary_tag = 4;

        int n_offsets = Wosize_val(v_offsets);
        int n_list_rows = Wosize_val(v_present);
        int n_total_vals = 0;
        if (n_offsets != n_list_rows + 1) {
          g_set_error_literal(&error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                              "list column: offset count does not match row count");
          break;
        }
        int offsets_ok = 1;
        int last_offset = 0;
        for (int k = 0; k < n_offsets; k++) {
          int off = Int_val(Field(v_offsets, k));
          if (off < 0 || (k > 0 && off < last_offset)) { offsets_ok = 0; break; }
          last_offset = off;
        }
        if (!offsets_ok) {
          g_set_error_literal(&error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                              "list column: offsets are not monotonically non-decreasing");
          break;
        }
        n_total_vals = last_offset;

        /* Count sub-columns */
        int n_sub_cols = 0;
        { value v_cnt = v_sub_cols_list;
          while (v_cnt != Val_emptylist) { n_sub_cols++; v_cnt = Field(v_cnt, 1); }
        }

        if (n_sub_cols == 0) {
          g_set_error_literal(&error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                              "list column: struct has no sub-columns");
          break;
        }

        GArrowField **sub_fields = g_new0(GArrowField *, n_sub_cols);
        GArrowArray **sub_arrays = g_new0(GArrowArray *, n_sub_cols);
        int sub_ok = 1;
        int si = 0;

        value v_sc = v_sub_cols_list;
        while (v_sc != Val_emptylist && sub_ok) {
          value v_sub = Field(v_sc, 0);
          const char *sub_name = String_val(Field(v_sub, 0));
          int sub_tag = Int_val(Field(v_sub, 1));
          value v_sub_tz = Field(v_sub, 2);
          value v_sub_data = Field(v_sub, 3);

          /* Tag 4 = Dictionary. Nested dictionary payloads are tuples
             (indices, levels, ordered), so only non-dictionary sub-columns
             use flat arrays that must match n_total_vals directly. */
          if (sub_tag != arrow_dictionary_tag && Wosize_val(v_sub_data) != n_total_vals) {
            sub_ok = 0;
            break;
          }

          GArrowDataType *sub_dtype = NULL;
          GArrowArrayBuilder *sub_builder = NULL;

          switch (sub_tag) {
            case 0: { /* Int64 */
              sub_dtype = (GArrowDataType *)garrow_int64_data_type_new();
              sub_builder = (GArrowArrayBuilder *)garrow_int64_array_builder_new();
              for (int j = 0; j < n_total_vals; j++) {
                value v_opt = Field(v_sub_data, j);
                if (Is_block(v_opt))
                  garrow_int64_array_builder_append_value(GARROW_INT64_ARRAY_BUILDER(sub_builder), Long_val(Field(v_opt, 0)), &error);
                else
                  garrow_array_builder_append_null(sub_builder, &error);
                if (error) { sub_ok = 0; break; }
              }
              break;
            }
            case 1: { /* Float64 */
              sub_dtype = (GArrowDataType *)garrow_double_data_type_new();
              sub_builder = (GArrowArrayBuilder *)garrow_double_array_builder_new();
              for (int j = 0; j < n_total_vals; j++) {
                value v_opt = Field(v_sub_data, j);
                if (Is_block(v_opt))
                  garrow_double_array_builder_append_value(GARROW_DOUBLE_ARRAY_BUILDER(sub_builder), Double_val(Field(v_opt, 0)), &error);
                else
                  garrow_array_builder_append_null(sub_builder, &error);
                if (error) { sub_ok = 0; break; }
              }
              break;
            }
            case 2: { /* Boolean */
              sub_dtype = (GArrowDataType *)garrow_boolean_data_type_new();
              sub_builder = (GArrowArrayBuilder *)garrow_boolean_array_builder_new();
              for (int j = 0; j < n_total_vals; j++) {
                value v_opt = Field(v_sub_data, j);
                if (Is_block(v_opt))
                  garrow_boolean_array_builder_append_value(GARROW_BOOLEAN_ARRAY_BUILDER(sub_builder), Bool_val(Field(v_opt, 0)), &error);
                else
                  garrow_array_builder_append_null(sub_builder, &error);
                if (error) { sub_ok = 0; break; }
              }
              break;
            }
            case 3: { /* String */
              sub_dtype = (GArrowDataType *)garrow_string_data_type_new();
              sub_builder = (GArrowArrayBuilder *)garrow_string_array_builder_new();
              for (int j = 0; j < n_total_vals; j++) {
                value v_opt = Field(v_sub_data, j);
                if (Is_block(v_opt))
                  garrow_string_array_builder_append_string(GARROW_STRING_ARRAY_BUILDER(sub_builder), String_val(Field(v_opt, 0)), &error);
                else
                  garrow_array_builder_append_null(sub_builder, &error);
                if (error) { sub_ok = 0; break; }
              }
              break;
            }
            case 4: { /* Dictionary */
              value v_dict_indices = Field(v_sub_data, 0);
              value v_dict_levels = Field(v_sub_data, 1);
              gboolean dict_ordered = Bool_val(Field(v_sub_data, 2));
              int n_indices = Wosize_val(v_dict_indices);

              if (n_indices != n_total_vals) {
                sub_ok = 0;
                break;
              }

              GArrowStringArrayBuilder *dict_builder = garrow_string_array_builder_new();
              value v_level_iter = v_dict_levels;
              while (v_level_iter != Val_emptylist) {
                value v_head = Field(v_level_iter, 0);
                garrow_string_array_builder_append_string(dict_builder, String_val(v_head), &error);
                if (error) break;
                v_level_iter = Field(v_level_iter, 1);
              }
              if (error) {
                g_object_unref(dict_builder);
                sub_ok = 0;
                break;
              }

              GArrowArray *dict_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(dict_builder), &error);
              g_object_unref(dict_builder);
              if (error || dict_arr == NULL) {
                if (dict_arr) g_object_unref(dict_arr);
                sub_ok = 0;
                break;
              }

              GArrowInt32ArrayBuilder *idx_builder = garrow_int32_array_builder_new();
              for (int j = 0; j < n_indices; j++) {
                value v_opt = Field(v_dict_indices, j);
                if (Is_block(v_opt)) {
                  garrow_int32_array_builder_append_value(
                    idx_builder, (gint32)Long_val(Field(v_opt, 0)), &error);
                } else {
                  garrow_array_builder_append_null(GARROW_ARRAY_BUILDER(idx_builder), &error);
                }
                if (error) break;
              }
              if (error) {
                g_object_unref(idx_builder);
                g_object_unref(dict_arr);
                sub_ok = 0;
                break;
              }

              GArrowArray *idx_arr = garrow_array_builder_finish(GARROW_ARRAY_BUILDER(idx_builder), &error);
              g_object_unref(idx_builder);
              if (error || idx_arr == NULL) {
                if (idx_arr) g_object_unref(idx_arr);
                g_object_unref(dict_arr);
                sub_ok = 0;
                break;
              }

              GArrowDataType *idx_dtype = (GArrowDataType *)garrow_int32_data_type_new();
              GArrowDataType *val_dtype = (GArrowDataType *)garrow_string_data_type_new();
              sub_dtype = (GArrowDataType *)garrow_dictionary_data_type_new(idx_dtype, val_dtype, dict_ordered);
              g_object_unref(idx_dtype);
              g_object_unref(val_dtype);

              GArrowDictionaryArray *dict_array_obj = garrow_dictionary_array_new(
                sub_dtype, idx_arr, dict_arr, &error);
              g_object_unref(idx_arr);
              g_object_unref(dict_arr);

              if (error || dict_array_obj == NULL) {
                if (dict_array_obj) g_object_unref(dict_array_obj);
                if (sub_dtype) g_object_unref(sub_dtype);
                sub_dtype = NULL;
                sub_ok = 0;
                break;
              }

              sub_fields[si] = garrow_field_new(sub_name, sub_dtype);
              sub_arrays[si] = GARROW_ARRAY(dict_array_obj);
              g_object_unref(sub_dtype);
              sub_dtype = NULL;
              si++;
              break;
            }
            case 7: { /* Date32 */
              sub_dtype = (GArrowDataType *)garrow_date32_data_type_new();
              sub_builder = (GArrowArrayBuilder *)garrow_date32_array_builder_new();
              for (int j = 0; j < n_total_vals; j++) {
                value v_opt = Field(v_sub_data, j);
                if (Is_block(v_opt))
                  garrow_date32_array_builder_append_value(GARROW_DATE32_ARRAY_BUILDER(sub_builder), (gint32)Long_val(Field(v_opt, 0)), &error);
                else
                  garrow_array_builder_append_null(sub_builder, &error);
                if (error) { sub_ok = 0; break; }
              }
              break;
            }
            case 8: { /* Timestamp */
              const gchar *tz_str = NULL;
              if (Is_block(v_sub_tz))
                tz_str = String_val(Field(v_sub_tz, 0));
              GArrowTimestampDataType *timestamp_dtype =
                GARROW_TIMESTAMP_DATA_TYPE(
                  create_timestamp_data_type_with_tz_string(
                    GARROW_TIME_UNIT_MICRO, tz_str));
              sub_dtype = (GArrowDataType *)timestamp_dtype;
              sub_builder = (GArrowArrayBuilder *)garrow_timestamp_array_builder_new(timestamp_dtype);
              for (int j = 0; j < n_total_vals; j++) {
                value v_opt = Field(v_sub_data, j);
                if (Is_block(v_opt))
                  garrow_timestamp_array_builder_append_value(
                    GARROW_TIMESTAMP_ARRAY_BUILDER(sub_builder),
                    Int64_val(Field(v_opt, 0)),
                    &error);
                else
                  garrow_array_builder_append_null(sub_builder, &error);
                if (error) { sub_ok = 0; break; }
              }
              break;
            }
            default:
              sub_ok = 0;
              break;
          }

          if (sub_ok && sub_builder) {
            GArrowArray *sub_array = garrow_array_builder_finish(sub_builder, &error);
            g_object_unref(sub_builder);
            if (error || sub_array == NULL) {
              if (sub_array) g_object_unref(sub_array);
              if (sub_dtype) g_object_unref(sub_dtype);
              sub_ok = 0;
            } else {
              sub_fields[si] = garrow_field_new(sub_name, sub_dtype);
              sub_arrays[si] = sub_array;
              g_object_unref(sub_dtype);
              si++;
            }
          } else {
            if (sub_builder) g_object_unref(sub_builder);
            if (sub_dtype) g_object_unref(sub_dtype);
          }

          v_sc = Field(v_sc, 1);
        }

        if (!sub_ok || si == 0) {
          for (int k = 0; k < si; k++) {
            g_object_unref(sub_fields[k]);
            g_object_unref(sub_arrays[k]);
          }
          g_free(sub_fields);
          g_free(sub_arrays);
          if (!error)
            g_set_error_literal(&error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                                "list column: sub-column building failed");
          break;
        }

        /* Build struct data type from sub-fields */
        GList *field_list = NULL;
        for (int k = 0; k < si; k++)
          field_list = g_list_append(field_list, sub_fields[k]);
        GArrowStructDataType *struct_dtype_obj =
          garrow_struct_data_type_new(field_list);

        /* Build struct array from sub-arrays */
        GList *array_list = NULL;
        for (int k = 0; k < si; k++)
          array_list = g_list_append(array_list, sub_arrays[k]);
        GArrowStructArray *struct_arr_obj = garrow_struct_array_new(
          GARROW_DATA_TYPE(struct_dtype_obj), n_total_vals,
          array_list, NULL, 0);

        g_list_free(field_list);
        g_list_free(array_list);
        for (int k = 0; k < si; k++) {
          g_object_unref(sub_fields[k]);
          g_object_unref(sub_arrays[k]);
        }
        g_free(sub_fields);
        g_free(sub_arrays);

        if (struct_arr_obj == NULL) {
          g_object_unref(struct_dtype_obj);
          g_set_error_literal(&error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                              "list column: struct array construction failed");
          break;
        }

        /* Build offsets buffer (int32) */
        gint32 *offsets_raw = g_new(gint32, n_offsets);
        for (int k = 0; k < n_offsets; k++) {
          offsets_raw[k] = (gint32)Int_val(Field(v_offsets, k));
        }
        GBytes *offsets_bytes = g_bytes_new(offsets_raw, n_offsets * sizeof(gint32));
        GArrowBuffer *offsets_buf = garrow_buffer_new_bytes(offsets_bytes);
        g_bytes_unref(offsets_bytes);
        g_free(offsets_raw);

        /* Build null bitmap */
        int n_nulls = 0;
        int bitmap_bytes = (n_list_rows + 7) / 8;
        guint8 *bitmap_raw = g_new0(guint8, bitmap_bytes > 0 ? bitmap_bytes : 1);
        for (int k = 0; k < n_list_rows; k++) {
          if (Bool_val(Field(v_present, k)))
            bitmap_raw[k / 8] |= (guint8)(1 << (k % 8));
          else
            n_nulls++;
        }
        GArrowBuffer *null_bmp = NULL;
        if (n_nulls > 0) {
          GBytes *null_bytes = g_bytes_new(bitmap_raw, bitmap_bytes);
          null_bmp = garrow_buffer_new_bytes(null_bytes);
          g_bytes_unref(null_bytes);
        }
        g_free(bitmap_raw);

        /* Create list data type */
        GArrowField *item_field = garrow_field_new(
          "item", GARROW_DATA_TYPE(struct_dtype_obj));
        GArrowListDataType *list_dtype_obj =
          garrow_list_data_type_new(item_field);
        g_object_unref(item_field);

        /* Create list array */
        GArrowListArray *list_arr_obj = garrow_list_array_new(
          GARROW_DATA_TYPE(list_dtype_obj),
          n_list_rows, offsets_buf,
          GARROW_ARRAY(struct_arr_obj),
          null_bmp, n_nulls);
        g_object_unref(struct_dtype_obj);
        if (list_arr_obj == NULL) {
          if (null_bmp) g_object_unref(null_bmp);
          g_object_unref(offsets_buf);
          g_object_unref(struct_arr_obj);
          g_object_unref(list_dtype_obj);
          g_set_error_literal(&error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                              "list column: list array construction failed");
          break;
        }

        /* KNOWN LEAK: offsets_buf, null_bmp, and struct_arr_obj are intentionally
           leaked here. Unreffing them causes invalid nested reads (use-after-free)
           because garrow_list_array_new does not properly increment the GObject
           ref count on these inputs — it only holds a std::shared_ptr to the
           underlying Arrow data via a GArrowArray fallback path. The GArrowBuffer
           / GArrowStructArray can be freed while the list array still references
           the backing memory. Remove these comments only after verifying Arrow
           GLib >= 23.0.0 has fixed this: the transfer semantics of the buffers
           passed to garrow_list_array_new must be fully-owned (transfer full). */
        /* if (null_bmp) g_object_unref(null_bmp); */
        /* g_object_unref(offsets_buf); */
        /* g_object_unref(struct_arr_obj); */

        /* Wrap in chunked array */
        GList *lchunks = g_list_append(NULL, list_arr_obj);
        GArrowChunkedArray *lchunked = garrow_chunked_array_new(lchunks, &error);
        g_list_free(lchunks);
        g_object_unref(list_arr_obj);

        if (error || lchunked == NULL) {
          if (lchunked) g_object_unref(lchunked);
          g_object_unref(list_dtype_obj);
          if (!error)
            g_set_error_literal(&error, G_FILE_ERROR, G_FILE_ERROR_FAILED,
                                "list column: chunked array construction failed");
          break;
        }

        GArrowField *list_field_obj = garrow_field_new(
          name, GARROW_DATA_TYPE(list_dtype_obj));
        fields = g_list_append(fields, list_field_obj);
        columns = g_list_append(columns, lchunked);
        g_object_unref(list_dtype_obj);
        dtype = NULL;
        builder = NULL;
        break;
      }
      case 6: // Null
        dtype = (GArrowDataType *)garrow_null_data_type_new();
        builder = (GArrowArrayBuilder *)garrow_null_array_builder_new();
        for (int i = 0; i < n_rows; i++) {
          garrow_array_builder_append_null(builder, &error);
          if (error) break;
        }
        break;
      case 7: // Date32 (days since epoch)
        dtype = (GArrowDataType *)garrow_date32_data_type_new();
        builder = (GArrowArrayBuilder *)garrow_date32_array_builder_new();
        for (int i = 0; i < n_rows; i++) {
          value v_opt = Field(v_arr, i);
          if (Is_block(v_opt)) { // Some(days)
            garrow_date32_array_builder_append_value(GARROW_DATE32_ARRAY_BUILDER(builder), (gint32)Long_val(Field(v_opt, 0)), &error);
          } else {
            garrow_array_builder_append_null(builder, &error);
          }
          if (error) break;
        }
        break;
      case 8: { // Timestamp (microseconds since epoch)
        const gchar *tz_str = NULL;
        if (Is_block(v_time_zone))
          tz_str = String_val(Field(v_time_zone, 0));
        GArrowTimestampDataType *timestamp_dtype =
          GARROW_TIMESTAMP_DATA_TYPE(
            create_timestamp_data_type_with_tz_string(
              GARROW_TIME_UNIT_MICRO, tz_str));
        dtype = (GArrowDataType *)timestamp_dtype;
        builder = (GArrowArrayBuilder *)garrow_timestamp_array_builder_new(timestamp_dtype);
        for (int i = 0; i < n_rows; i++) {
          value v_opt = Field(v_arr, i);
          if (Is_block(v_opt)) { // Some(micros)
            garrow_timestamp_array_builder_append_value(
              GARROW_TIMESTAMP_ARRAY_BUILDER(builder),
              Int64_val(Field(v_opt, 0)),
              &error);
          } else {
            garrow_array_builder_append_null(builder, &error);
          }
          if (error) break;
        }
        break;
      }
      default:
        break;
    }

    if (error) {
      if (builder) g_object_unref(builder);
      if (dtype) g_object_unref(dtype);
      break;
    }

    if (builder) {
      GArrowArray *array = garrow_array_builder_finish(builder, &error);
      if (error) {
         g_object_unref(builder);
         if (dtype) g_object_unref(dtype);
         break;
      }
      GList *chunks = g_list_append(NULL, array);
      GArrowChunkedArray *chunked = garrow_chunked_array_new(chunks, &error);
      g_list_free(chunks);
      g_object_unref(builder);
      g_object_unref(array);

      if (error) {
         if (dtype) g_object_unref(dtype);
         break;
      }

      GArrowField *field = garrow_field_new(name, dtype);
      fields = g_list_append(fields, field);
      columns = g_list_append(columns, chunked);
      if (dtype) g_object_unref(dtype);
      dtype = NULL;
    }

    v_iter = Field(v_iter, 1);
  }

  GArrowTable *table = NULL;
  if (fields && columns) {
    GArrowSchema *schema = garrow_schema_new(fields);
    guint n = g_list_length(columns);
    GArrowChunkedArray **cols_arr = g_new(GArrowChunkedArray *, n);
    GList *iter = columns;
    for (guint i = 0; i < n; i++) {
        cols_arr[i] = (GArrowChunkedArray *)iter->data;
        iter = iter->next;
    }
    table = garrow_table_new_chunked_arrays(schema, cols_arr, n, &error);
    g_free(cols_arr);
    g_object_unref(schema);
  }

  if (fields) g_list_free_full(fields, g_object_unref);
  if (columns) g_list_free_full(columns, g_object_unref);

  if (table == NULL) {
    if (error) {
      // printf("[DEBUG C] table creation error: %s\n", error->message);
      g_error_free(error);
    }
    CAMLreturn(Val_none);
  }

  v_res = caml_alloc(1, 0);
  Store_field(v_res, 0, caml_copy_nativeint((intnat)table));
  CAMLreturn(v_res);
}

/* ===================================================================== */
/* Arrow Window Operations                                               */
/* ===================================================================== */

/* --- Sort indices ---------------------------------------------------- */
/* (nativeint table_ptr, string col_name, bool ascending) -> int array option
   Returns 0-based row indices that would sort the column, NULLs last. */

typedef struct {
  gint64 index;
  gdouble value;
  gboolean is_null;
} SortTriple;

static int sort_triple_cmp_asc(const void *a, const void *b) {
  const SortTriple *sa = (const SortTriple *)a;
  const SortTriple *sb = (const SortTriple *)b;
  if (sa->is_null && sb->is_null) return 0;
  if (sa->is_null) return 1;   /* NULLs last */
  if (sb->is_null) return -1;
  if (sa->value < sb->value) return -1;
  if (sa->value > sb->value) return 1;
  /* Stable tie-break by original index */
  return (sa->index < sb->index) ? -1 : (sa->index > sb->index) ? 1 : 0;
}

static int sort_triple_cmp_desc(const void *a, const void *b) {
  const SortTriple *sa = (const SortTriple *)a;
  const SortTriple *sb = (const SortTriple *)b;
  if (sa->is_null && sb->is_null) return 0;
  if (sa->is_null) return 1;   /* NULLs last */
  if (sb->is_null) return -1;
  if (sa->value > sb->value) return -1;
  if (sa->value < sb->value) return 1;
  return (sa->index < sb->index) ? -1 : (sa->index > sb->index) ? 1 : 0;
}

CAMLprim value caml_arrow_compute_sort_indices(value v_ptr, value v_col, value v_asc) {
  CAMLparam3(v_ptr, v_col, v_asc);
  CAMLlocal2(v_result, v_arr);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col);
  int ascending = Bool_val(v_asc);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);
  if (col_idx < 0) CAMLreturn(Val_none);

  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, col_idx);
  if (chunked == NULL) CAMLreturn(Val_none);

  NumericChunkCursor cursor;
  numeric_chunk_cursor_init(&cursor, chunked);

  SortTriple *triples = (SortTriple *)malloc(sizeof(SortTriple) * (size_t)nrows);
  if (triples == NULL) {
    numeric_chunk_cursor_destroy(&cursor);
    g_object_unref(chunked);
    CAMLreturn(Val_none);
  }

  gboolean supported = TRUE;
  for (gint64 i = 0; i < nrows; i++) {
    triples[i].index = i;
    if (!get_numeric_value(&cursor, i, &triples[i].is_null, &triples[i].value)) {
      supported = FALSE;
      break;
    }
  }
  numeric_chunk_cursor_destroy(&cursor);
  g_object_unref(chunked);

  if (!supported) {
    free(triples);
    CAMLreturn(Val_none);
  }

  qsort(triples, (size_t)nrows,
        sizeof(SortTriple),
        ascending ? sort_triple_cmp_asc : sort_triple_cmp_desc);

  v_arr = caml_alloc(nrows, 0);
  for (gint64 i = 0; i < nrows; i++) {
    Store_field(v_arr, i, Val_int((int)triples[i].index));
  }
  free(triples);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, v_arr);
  CAMLreturn(v_result);
}

/* --- Dense rank ------------------------------------------------------ */
/* (nativeint table_ptr, string col_name) -> int option array option
   Assigns dense ranks (no gaps) to non-NULL numeric values.
   NULL positions receive None; ranked positions receive Some(rank). */

typedef struct {
  gint64 row_index;
  gdouble value;
} RankPair;

static int rank_pair_cmp(const void *a, const void *b) {
  const RankPair *ra = (const RankPair *)a;
  const RankPair *rb = (const RankPair *)b;
  if (ra->value < rb->value) return -1;
  if (ra->value > rb->value) return 1;
  /* Stable tie-break by original row index */
  return (ra->row_index < rb->row_index) ? -1 : (ra->row_index > rb->row_index) ? 1 : 0;
}

CAMLprim value caml_arrow_compute_dense_rank(value v_ptr, value v_col) {
  CAMLparam2(v_ptr, v_col);
  CAMLlocal3(v_result, v_arr, v_some);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);
  if (col_idx < 0) CAMLreturn(Val_none);

  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, col_idx);
  if (chunked == NULL) CAMLreturn(Val_none);

  NumericChunkCursor cursor;
  numeric_chunk_cursor_init(&cursor, chunked);

  /* Separate NULL and non-NULL rows */
  gboolean *is_null_flag = (gboolean *)malloc(sizeof(gboolean) * (size_t)nrows);
  RankPair *pairs = (RankPair *)malloc(sizeof(RankPair) * (size_t)nrows);
  if (is_null_flag == NULL || pairs == NULL) {
    free(is_null_flag);
    free(pairs);
    numeric_chunk_cursor_destroy(&cursor);
    g_object_unref(chunked);
    CAMLreturn(Val_none);
  }

  gint64 n_valid = 0;
  gboolean supported = TRUE;
  for (gint64 i = 0; i < nrows; i++) {
    gboolean is_null;
    gdouble val;
    if (!get_numeric_value(&cursor, i, &is_null, &val)) {
      supported = FALSE;
      break;
    }
    is_null_flag[i] = is_null;
    if (!is_null) {
      pairs[n_valid].row_index = i;
      pairs[n_valid].value = val;
      n_valid++;
    }
  }
  numeric_chunk_cursor_destroy(&cursor);
  g_object_unref(chunked);

  if (!supported) {
    free(is_null_flag);
    free(pairs);
    CAMLreturn(Val_none);
  }

  /* Sort non-null pairs by value */
  qsort(pairs, (size_t)n_valid, sizeof(RankPair), rank_pair_cmp);

  /* Assign dense ranks: same value → same rank, no gaps */
  int *ranks = (int *)calloc((size_t)nrows, sizeof(int));
  if (ranks == NULL) {
    free(is_null_flag);
    free(pairs);
    CAMLreturn(Val_none);
  }

  if (n_valid > 0) {
    int current_rank = 1;
    ranks[pairs[0].row_index] = current_rank;
    for (gint64 i = 1; i < n_valid; i++) {
      if (pairs[i].value != pairs[i - 1].value) {
        current_rank++;
      }
      ranks[pairs[i].row_index] = current_rank;
    }
  }
  free(pairs);

  /* Build int option array: None for NULLs, Some(rank) for others */
  v_arr = caml_alloc(nrows, 0);
  for (gint64 i = 0; i < nrows; i++) {
    if (is_null_flag[i]) {
      Store_field(v_arr, i, Val_none);
    } else {
      v_some = caml_alloc(1, 0);
      Store_field(v_some, 0, Val_int(ranks[i]));
      Store_field(v_arr, i, v_some);
    }
  }
  free(is_null_flag);
  free(ranks);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, v_arr);
  CAMLreturn(v_result);
}

/* --- Generalized rank ------------------------------------------------ */
/* (nativeint table_ptr, string col_name, int rank_type) -> int option array option
   rank_type: 0 = row_number, 1 = min_rank, 2 = dense_rank */

CAMLprim value caml_arrow_compute_rank(value v_ptr, value v_col, value v_rank_type) {
  CAMLparam3(v_ptr, v_col, v_rank_type);
  CAMLlocal3(v_result, v_arr, v_some);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col);
  int rank_type = Int_val(v_rank_type);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  g_object_unref(schema);
  if (col_idx < 0) CAMLreturn(Val_none);

  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, col_idx);
  if (chunked == NULL) CAMLreturn(Val_none);

  NumericChunkCursor cursor;
  numeric_chunk_cursor_init(&cursor, chunked);

  gboolean *is_null_flag = (gboolean *)malloc(sizeof(gboolean) * (size_t)nrows);
  RankPair *pairs = (RankPair *)malloc(sizeof(RankPair) * (size_t)nrows);
  if (is_null_flag == NULL || pairs == NULL) {
    free(is_null_flag);
    free(pairs);
    numeric_chunk_cursor_destroy(&cursor);
    g_object_unref(chunked);
    CAMLreturn(Val_none);
  }

  gint64 n_valid = 0;
  gboolean supported = TRUE;
  for (gint64 i = 0; i < nrows; i++) {
    gboolean is_null;
    gdouble val;
    if (!get_numeric_value(&cursor, i, &is_null, &val)) {
      supported = FALSE;
      break;
    }
    is_null_flag[i] = is_null;
    if (!is_null) {
      pairs[n_valid].row_index = i;
      pairs[n_valid].value = val;
      n_valid++;
    }
  }
  numeric_chunk_cursor_destroy(&cursor);
  g_object_unref(chunked);

  if (!supported) {
    free(is_null_flag);
    free(pairs);
    CAMLreturn(Val_none);
  }

  qsort(pairs, (size_t)n_valid, sizeof(RankPair), rank_pair_cmp);

  int *ranks = (int *)calloc((size_t)nrows, sizeof(int));
  if (ranks == NULL) {
    free(is_null_flag);
    free(pairs);
    CAMLreturn(Val_none);
  }

  if (n_valid > 0) {
    switch (rank_type) {
      case 0: {
        /* row_number: sequential 1..n among non-NULL values */
        for (gint64 i = 0; i < n_valid; i++) {
          ranks[pairs[i].row_index] = (int)(i + 1);
        }
        break;
      }
      case 1: {
        /* min_rank: ties get minimum rank, gaps after ties */
        int current_rank = 1;
        ranks[pairs[0].row_index] = current_rank;
        for (gint64 i = 1; i < n_valid; i++) {
          if (pairs[i].value != pairs[i - 1].value) {
            current_rank = (int)(i + 1);
          }
          ranks[pairs[i].row_index] = current_rank;
        }
        break;
      }
      case 2: {
        /* dense_rank: ties get same rank, no gaps */
        int current_rank = 1;
        ranks[pairs[0].row_index] = current_rank;
        for (gint64 i = 1; i < n_valid; i++) {
          if (pairs[i].value != pairs[i - 1].value) {
            current_rank++;
          }
          ranks[pairs[i].row_index] = current_rank;
        }
        break;
      }
      default:
        /* Unknown rank type — fall through with zero ranks, treated below */
        break;
    }
  }
  free(pairs);

  v_arr = caml_alloc(nrows, 0);
  for (gint64 i = 0; i < nrows; i++) {
    if (is_null_flag[i]) {
      Store_field(v_arr, i, Val_none);
    } else {
      v_some = caml_alloc(1, 0);
      Store_field(v_some, 0, Val_int(ranks[i]));
      Store_field(v_arr, i, v_some);
    }
  }
  free(is_null_flag);
  free(ranks);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, v_arr);
  CAMLreturn(v_result);
}

/* --- Lag column ------------------------------------------------------ */
/* (nativeint table_ptr, string col_name, int offset) -> nativeint option
   Shifts a numeric column forward by `offset` rows, filling NAs at start.
   Returns a new table with the column replaced. */

CAMLprim value caml_arrow_compute_lag_column(value v_ptr, value v_col, value v_offset) {
  CAMLparam3(v_ptr, v_col, v_offset);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col);
  int offset = Int_val(v_offset);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  if (col_idx < 0) {
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GArrowField *field = garrow_schema_get_field(schema, col_idx);
  /* dtype is transfer-none from garrow_field_get_data_type — owned by field,
     do not unref dtype separately; field is unreffed after use. */
  GArrowDataType *dtype = garrow_field_get_data_type(field);

  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, col_idx);
  if (chunked == NULL) {
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  NumericChunkCursor cursor;
  numeric_chunk_cursor_init(&cursor, chunked);

  GError *error = NULL;
  GArrowArrayBuilder *builder = NULL;
  gboolean is_int64 = GARROW_IS_INT64_DATA_TYPE(dtype);
  gboolean is_double = GARROW_IS_DOUBLE_DATA_TYPE(dtype);

  if (is_int64) {
    builder = (GArrowArrayBuilder *)garrow_int64_array_builder_new();
  } else if (is_double) {
    builder = (GArrowArrayBuilder *)garrow_double_array_builder_new();
  } else {
    /* Unsupported column type — return None to trigger OCaml fallback */
    numeric_chunk_cursor_destroy(&cursor);
    g_object_unref(chunked);
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  for (gint64 i = 0; i < nrows; i++) {
    gint64 src_row = i - (gint64)offset;
    if (src_row < 0 || src_row >= nrows) {
      garrow_array_builder_append_null(builder, &error);
    } else {
      gboolean is_null;
      gdouble val;
      if (!get_numeric_value(&cursor, src_row, &is_null, &val) || is_null) {
        garrow_array_builder_append_null(builder, &error);
      } else if (is_int64) {
        garrow_int64_array_builder_append_value(
            GARROW_INT64_ARRAY_BUILDER(builder), (gint64)val, &error);
      } else {
        garrow_double_array_builder_append_value(
            GARROW_DOUBLE_ARRAY_BUILDER(builder), val, &error);
      }
    }
    if (error) { g_error_free(error); error = NULL; }
  }
  numeric_chunk_cursor_destroy(&cursor);
  g_object_unref(chunked);

  GArrowArray *arr = garrow_array_builder_finish(builder, &error);
  g_object_unref(builder);
  if (arr == NULL) {
    if (error) g_error_free(error);
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GList *chunk_list = g_list_append(NULL, arr);
  GArrowChunkedArray *new_ca = garrow_chunked_array_new(chunk_list, &error);
  g_list_free_full(chunk_list, g_object_unref);
  if (new_ca == NULL) {
    if (error) g_error_free(error);
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GArrowField *new_field = garrow_field_new(col_name, dtype);
  g_object_unref(field);
  g_object_unref(schema);

  GArrowTable *tmp = garrow_table_remove_column(table, col_idx, &error);
  if (tmp == NULL) {
    g_object_unref(new_ca);
    g_object_unref(new_field);
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowTable *result = garrow_table_add_column(tmp, col_idx, new_field, new_ca, &error);
  g_object_unref(tmp);
  g_object_unref(new_ca);
  g_object_unref(new_field);
  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* --- Lead column ----------------------------------------------------- */
/* (nativeint table_ptr, string col_name, int offset) -> nativeint option
   Shifts a numeric column backward by `offset` rows, filling NAs at end.
   Returns a new table with the column replaced. */

CAMLprim value caml_arrow_compute_lead_column(value v_ptr, value v_col, value v_offset) {
  CAMLparam3(v_ptr, v_col, v_offset);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  const char *col_name = String_val(v_col);
  int offset = Int_val(v_offset);

  GArrowSchema *schema = garrow_table_get_schema(table);
  gint col_idx = garrow_schema_get_field_index(schema, col_name);
  if (col_idx < 0) {
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GArrowField *field = garrow_schema_get_field(schema, col_idx);
  /* dtype is transfer-none from garrow_field_get_data_type — owned by field,
     do not unref dtype separately; field is unreffed after use. */
  GArrowDataType *dtype = garrow_field_get_data_type(field);

  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowChunkedArray *chunked = garrow_table_get_column_data(table, col_idx);
  if (chunked == NULL) {
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  NumericChunkCursor cursor;
  numeric_chunk_cursor_init(&cursor, chunked);

  GError *error = NULL;
  GArrowArrayBuilder *builder = NULL;
  gboolean is_int64 = GARROW_IS_INT64_DATA_TYPE(dtype);
  gboolean is_double = GARROW_IS_DOUBLE_DATA_TYPE(dtype);

  if (is_int64) {
    builder = (GArrowArrayBuilder *)garrow_int64_array_builder_new();
  } else if (is_double) {
    builder = (GArrowArrayBuilder *)garrow_double_array_builder_new();
  } else {
    numeric_chunk_cursor_destroy(&cursor);
    g_object_unref(chunked);
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  for (gint64 i = 0; i < nrows; i++) {
    gint64 src_row = i + (gint64)offset;
    if (src_row < 0 || src_row >= nrows) {
      garrow_array_builder_append_null(builder, &error);
    } else {
      gboolean is_null;
      gdouble val;
      if (!get_numeric_value(&cursor, src_row, &is_null, &val) || is_null) {
        garrow_array_builder_append_null(builder, &error);
      } else if (is_int64) {
        garrow_int64_array_builder_append_value(
            GARROW_INT64_ARRAY_BUILDER(builder), (gint64)val, &error);
      } else {
        garrow_double_array_builder_append_value(
            GARROW_DOUBLE_ARRAY_BUILDER(builder), val, &error);
      }
    }
    if (error) { g_error_free(error); error = NULL; }
  }
  numeric_chunk_cursor_destroy(&cursor);
  g_object_unref(chunked);

  GArrowArray *arr = garrow_array_builder_finish(builder, &error);
  g_object_unref(builder);
  if (arr == NULL) {
    if (error) g_error_free(error);
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GList *chunk_list = g_list_append(NULL, arr);
  GArrowChunkedArray *new_ca = garrow_chunked_array_new(chunk_list, &error);
  g_list_free_full(chunk_list, g_object_unref);
  if (new_ca == NULL) {
    if (error) g_error_free(error);
    g_object_unref(field);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  GArrowField *new_field = garrow_field_new(col_name, dtype);
  g_object_unref(field);
  g_object_unref(schema);

  GArrowTable *tmp = garrow_table_remove_column(table, col_idx, &error);
  if (tmp == NULL) {
    g_object_unref(new_ca);
    g_object_unref(new_field);
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  GArrowTable *result = garrow_table_add_column(tmp, col_idx, new_field, new_ca, &error);
  g_object_unref(tmp);
  g_object_unref(new_ca);
  g_object_unref(new_field);
  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_result);
}

/* --- Optimized group-by ---------------------------------------------- */
/* Same interface as caml_arrow_table_group_by but with pre-sized hash table
   and faster key concatenation for high-cardinality data.
   Uses the existing GroupedTable struct for the return value. */

/* Hash helper: compute a quick 64-bit hash for a numeric cell to avoid
   string formatting overhead on high-cardinality numeric columns. */
static guint64
numeric_cell_hash(GArrowArray *chunk, gint64 offset) {
  guint64 bits = 0;
  if (GARROW_IS_INT64_ARRAY(chunk)) {
    gint64 v = garrow_int64_array_get_value(GARROW_INT64_ARRAY(chunk), offset);
    memcpy(&bits, &v, sizeof(gint64));
  } else if (GARROW_IS_INT32_ARRAY(chunk)) {
    gint32 v = garrow_int32_array_get_value(GARROW_INT32_ARRAY(chunk), offset);
    bits = (guint64)(guint32)v;
  } else if (GARROW_IS_INT16_ARRAY(chunk)) {
    gint16 v = garrow_int16_array_get_value(GARROW_INT16_ARRAY(chunk), offset);
    bits = (guint64)(guint16)v;
  } else if (GARROW_IS_UINT32_ARRAY(chunk)) {
    guint32 v = garrow_uint32_array_get_value(GARROW_UINT32_ARRAY(chunk), offset);
    bits = (guint64)v;
  } else if (GARROW_IS_DOUBLE_ARRAY(chunk)) {
    gdouble v = garrow_double_array_get_value(GARROW_DOUBLE_ARRAY(chunk), offset);
    memcpy(&bits, &v, sizeof(gdouble));
  } else if (GARROW_IS_FLOAT_ARRAY(chunk)) {
    gfloat v = garrow_float_array_get_value(GARROW_FLOAT_ARRAY(chunk), offset);
    guint32 u;
    memcpy(&u, &v, sizeof(gfloat));
    bits = (guint64)u;
  } else {
    bits = 0;
  }
  return bits;
}

CAMLprim value caml_arrow_group_by_optimized(value v_ptr, value v_key_names) {
  CAMLparam2(v_ptr, v_key_names);
  CAMLlocal1(v_result);

  GArrowTable *table = (GArrowTable *)Nativeint_val(v_ptr);
  gint64 nrows = garrow_table_get_n_rows(table);
  GArrowSchema *schema = garrow_table_get_schema(table);

  /* Count and resolve key column names → indices */
  int n_keys = 0;
  value iter = v_key_names;
  while (iter != Val_emptylist) {
    n_keys++;
    iter = Field(iter, 1);
  }
  if (n_keys == 0) {
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  int *key_indices = (int *)malloc(sizeof(int) * n_keys);
  int *key_types = (int *)malloc(sizeof(int) * n_keys);
  gchar **key_names = (gchar **)malloc(sizeof(gchar *) * n_keys);
  if (key_indices == NULL || key_types == NULL || key_names == NULL) {
    free(key_indices);
    free(key_types);
    free(key_names);
    g_object_unref(schema);
    CAMLreturn(Val_none);
  }

  iter = v_key_names;
  for (int i = 0; i < n_keys; i++) {
    value head = Field(iter, 0);
    const char *name = String_val(head);
    key_names[i] = g_strdup(name);
    key_indices[i] = garrow_schema_get_field_index(schema, name);
    if (key_indices[i] < 0) {
      for (int j = 0; j <= i; j++) g_free(key_names[j]);
      free(key_names);
      free(key_indices);
      free(key_types);
      g_object_unref(schema);
      CAMLreturn(Val_none);
    }

    GArrowField *field = garrow_schema_get_field(schema, key_indices[i]);
    GArrowDataType *dtype = garrow_field_get_data_type(field);
    /* Type tags match caml_arrow_table_get_schema conventions:
       0=Int, 1=Float64, 2=Bool, 3=String, 6=Other/Null, 7=Date */
    if (GARROW_IS_INT8_DATA_TYPE(dtype) || GARROW_IS_INT16_DATA_TYPE(dtype) ||
        GARROW_IS_INT32_DATA_TYPE(dtype) || GARROW_IS_INT64_DATA_TYPE(dtype) ||
        GARROW_IS_UINT8_DATA_TYPE(dtype) || GARROW_IS_UINT16_DATA_TYPE(dtype) ||
        GARROW_IS_UINT32_DATA_TYPE(dtype) || GARROW_IS_UINT64_DATA_TYPE(dtype))
                                                  key_types[i] = 0;
    else if (GARROW_IS_DOUBLE_DATA_TYPE(dtype))   key_types[i] = 1;
    else if (GARROW_IS_BOOLEAN_DATA_TYPE(dtype))  key_types[i] = 2;
    else if (GARROW_IS_STRING_DATA_TYPE(dtype) ||
             GARROW_IS_LARGE_STRING_DATA_TYPE(dtype))
                                                  key_types[i] = 3;
    else if (GARROW_IS_DATE32_DATA_TYPE(dtype) ||
             GARROW_IS_DATE64_DATA_TYPE(dtype))   key_types[i] = 7;
    else if (GARROW_IS_DICTIONARY_DATA_TYPE(dtype)) key_types[i] = 8;
    else                                          key_types[i] = 6;

    g_object_unref(field);
    iter = Field(iter, 1);
  }
  g_object_unref(schema);

  /* Fetch key column chunked arrays */
  GArrowChunkedArray **key_cols = (GArrowChunkedArray **)malloc(sizeof(GArrowChunkedArray *) * n_keys);
  if (key_cols == NULL) {
    for (int j = 0; j < n_keys; j++) g_free(key_names[j]);
    free(key_names); free(key_indices); free(key_types);
    CAMLreturn(Val_none);
  }
  for (int k = 0; k < n_keys; k++) {
    key_cols[k] = garrow_table_get_column_data(table, key_indices[k]);
  }

  /* GHashTable handles resizing automatically. There is no public pre-sizing API. */
  GHashTable *group_map = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);

  GPtrArray *group_order = g_ptr_array_new();
  GPtrArray *group_rows = g_ptr_array_new();
  GPtrArray *group_key_vals = g_ptr_array_new();

  /* Determine if we should use numeric hashing (all keys numeric and
     high-cardinality expected: nrows > 10000) */
  gboolean use_numeric_hash = (nrows > 10000);
  for (int k = 0; k < n_keys && use_numeric_hash; k++) {
    if (key_types[k] != 0 && key_types[k] != 1) {
      use_numeric_hash = FALSE;
    }
  }

  /* Pre-allocate per-key cursors for numeric columns when using fast path */
  NumericChunkCursor *key_cursors = NULL;
  if (use_numeric_hash) {
    key_cursors = (NumericChunkCursor *)malloc(sizeof(NumericChunkCursor) * n_keys);
    if (key_cursors != NULL) {
      for (int k = 0; k < n_keys; k++) {
        numeric_chunk_cursor_init(&key_cursors[k], key_cols[k]);
      }
    } else {
      use_numeric_hash = FALSE;
    }
  }

  /* Build composite key string for each row and group */
  GString *key_buf = g_string_sized_new(n_keys * 20);

  for (gint64 row = 0; row < nrows; row++) {
    g_string_truncate(key_buf, 0);

    gchar **cell_strs = NULL;
    if (use_numeric_hash && key_cursors != NULL) {
      /* Fast path: use numeric hash bytes directly */
      for (int k = 0; k < n_keys; k++) {
        if (k > 0) g_string_append_c(key_buf, '|');
        gint64 offset = 0;
        if (numeric_chunk_cursor_seek(&key_cursors[k], row, &offset) &&
            !garrow_array_is_null(key_cursors[k].chunk, offset)) {
          guint64 h = numeric_cell_hash(key_cursors[k].chunk, offset);
          g_string_append_printf(key_buf, "%" G_GUINT64_FORMAT, h);
        } else {
          g_string_append(key_buf, "N");
        }
      }
    } else {
      /* Standard path: string-format each key.
         Extract values once, reuse for composite key and storage. */
      cell_strs = (gchar **)malloc(sizeof(gchar *) * n_keys);
      for (int k = 0; k < n_keys; k++) {
        if (k > 0) g_string_append_c(key_buf, '|');
        cell_strs[k] = cell_value_as_string(table, key_indices[k], row);
        g_string_append(key_buf, cell_strs[k] ? cell_strs[k] : "N");
      }
    }

    gpointer existing = g_hash_table_lookup(group_map, key_buf->str);
    if (existing == NULL) {
      gchar *key_copy = g_strdup(key_buf->str);
      guint group_id = group_order->len;
      g_hash_table_insert(group_map, key_copy, GUINT_TO_POINTER(group_id + 1));
      g_ptr_array_add(group_order, g_strdup(key_buf->str));

      GArray *rows_arr = g_array_new(FALSE, FALSE, sizeof(gint64));
      g_array_append_val(rows_arr, row);
      g_ptr_array_add(group_rows, rows_arr);

      /* Store per-group key values */
      gchar **kv;
      if (cell_strs != NULL) {
        /* Standard path: reuse values already extracted */
        kv = cell_strs;
        cell_strs = NULL;
      } else {
        /* Numeric hash path: extract string values now.
           Note: first-encounter rows in high-cardinality data still pay
           the per-key string-formatting cost; the fast path only avoids it
           for existing-group lookups. */
        kv = (gchar **)malloc(sizeof(gchar *) * n_keys);
        for (int k = 0; k < n_keys; k++) {
          kv[k] = cell_value_as_string(table, key_indices[k], row);
        }
      }
      g_ptr_array_add(group_key_vals, kv);
    } else {
      if (cell_strs) {
        for (int k = 0; k < n_keys; k++) g_free(cell_strs[k]);
        free(cell_strs);
      }
      guint group_id = GPOINTER_TO_UINT(existing) - 1;
      GArray *rows_arr = (GArray *)g_ptr_array_index(group_rows, group_id);
      g_array_append_val(rows_arr, row);
    }
  }

  g_string_free(key_buf, TRUE);

  if (use_numeric_hash && key_cursors != NULL) {
    for (int k = 0; k < n_keys; k++) {
      numeric_chunk_cursor_destroy(&key_cursors[k]);
    }
    free(key_cursors);
  }

  for (int k = 0; k < n_keys; k++) g_object_unref(key_cols[k]);
  free(key_cols);

  int n_groups = (int)group_order->len;

  /* Build GroupedTable result and sort it to match R's convention */
  int *group_permutation = (int *)malloc(sizeof(int) * n_groups);
  for (int i = 0; i < n_groups; i++) group_permutation[i] = i;

  /* Pre-build level maps for dictionary keys so factor groups sort by level
     order (R-compatible), not by printed level string. */
  GHashTable **dict_level_maps = (GHashTable **)calloc((size_t)n_keys, sizeof(GHashTable *));
  for (int k = 0; k < n_keys; k++) {
    if (key_types[k] == 8) {
      dict_level_maps[k] = build_dict_level_map(table, key_indices[k]);
    }
  }

  GroupedTableSortContext sort_ctx = {
    .table = table,
    .n_keys = n_keys,
    .key_indices = key_indices,
    .key_types = key_types,
    .group_key_values = (gchar ***)group_key_vals->pdata,
    .dict_level_maps = dict_level_maps
  };

#if GLIB_CHECK_VERSION(2, 82, 0)
  g_sort_array(group_permutation, n_groups, sizeof(int),
               compare_group_keys, &sort_ctx);
#else
  g_qsort_with_data(group_permutation, n_groups, sizeof(int),
                    compare_group_keys, &sort_ctx);
#endif

  for (int k = 0; k < n_keys; k++) {
    if (dict_level_maps[k]) g_hash_table_unref(dict_level_maps[k]);
  }
  free(dict_level_maps);

  GroupedTable *gt = (GroupedTable *)malloc(sizeof(GroupedTable));
  if (gt == NULL) {
    /* Cleanup on allocation failure */
    free(group_permutation);
    for (int j = 0; j < n_keys; j++) g_free(key_names[j]);
    free(key_names); free(key_indices); free(key_types);
    g_hash_table_destroy(group_map);
    for (guint g = 0; g < (guint)n_groups; g++) {
      g_array_free((GArray *)g_ptr_array_index(group_rows, g), TRUE);
      gchar **kv = (gchar **)g_ptr_array_index(group_key_vals, g);
      for (int k = 0; k < n_keys; k++) g_free(kv[k]);
      free(kv);
    }
    g_ptr_array_free(group_order, TRUE);
    g_ptr_array_free(group_rows, TRUE);
    g_ptr_array_free(group_key_vals, TRUE);
    CAMLreturn(Val_none);
  }

  gt->table = g_object_ref(table);
  gt->n_groups = n_groups;
  gt->n_keys = n_keys;
  gt->key_names = key_names;
  gt->group_sizes = (int *)malloc(sizeof(int) * n_groups);
  gt->group_row_indices = (gint64 **)malloc(sizeof(gint64 *) * n_groups);
  gt->group_key_values = (gchar ***)malloc(sizeof(gchar **) * n_groups);

  for (int i = 0; i < n_groups; i++) {
    int g = group_permutation[i];
    GArray *rows_arr = (GArray *)g_ptr_array_index(group_rows, g);
    gt->group_sizes[i] = (int)rows_arr->len;
    gt->group_row_indices[i] = (gint64 *)malloc(sizeof(gint64) * rows_arr->len);
    memcpy(gt->group_row_indices[i], rows_arr->data, sizeof(gint64) * rows_arr->len);
    /* GArray itself will be free'd later */

    gt->group_key_values[i] = (gchar **)g_ptr_array_index(group_key_vals, g);
  }

  for (int g = 0; g < n_groups; g++) {
    GArray *rows_arr = (GArray *)g_ptr_array_index(group_rows, g);
    g_array_free(rows_arr, TRUE);
  }

  free(group_permutation);
  g_hash_table_destroy(group_map);

  g_ptr_array_free(group_order, TRUE);
  g_ptr_array_free(group_rows, FALSE);     /* elements transferred to gt */
  g_ptr_array_free(group_key_vals, FALSE); /* elements transferred to gt */

  free(key_indices);
  free(key_types);

  v_result = caml_alloc(1, 0);
  Store_field(v_result, 0, caml_copy_nativeint((intnat)gt));
  CAMLreturn(v_result);
}

/* Vertical concatenation of multiple tables.
   Args: v_table_ptrs (nativeint list)
   Returns: Some(new_table_ptr) or None on failure. */
CAMLprim value caml_arrow_table_concatenate(value v_table_ptrs) {
  CAMLparam1(v_table_ptrs);
  CAMLlocal1(v_head);

  GList *all_tables = NULL;
  value v_curr = v_table_ptrs;
  while (v_curr != Val_emptylist) {
    v_head = Field(v_curr, 0);
    GArrowTable *table = (GArrowTable *)Nativeint_val(v_head);
    if (table != NULL) {
      all_tables = g_list_prepend(all_tables, table);
    }
    v_curr = Field(v_curr, 1);
  }

  if (all_tables == NULL) {
    CAMLreturn(Val_none);
  }

  all_tables = g_list_reverse(all_tables);
  GArrowTable *first = (GArrowTable *)all_tables->data;
  GList *others = all_tables->next;

  GError *error = NULL;
  GArrowTable *result = garrow_table_concatenate(first, others, NULL, &error);

  g_list_free(all_tables);

  if (result == NULL) {
    if (error) g_error_free(error);
    CAMLreturn(Val_none);
  }

  CAMLlocal1(v_res);
  v_res = caml_alloc(1, 0);
  Store_field(v_res, 0, caml_copy_nativeint((intnat)result));
  CAMLreturn(v_res);
}
