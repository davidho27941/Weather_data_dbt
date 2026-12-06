{# ----------------------------------------------------------------------------
   station_type_label

   Station classification from the CODiS station list. One rule for every
   model, so a station carries the same label in the dimension, the
   10-minute fact and the rollups.

   `codis_attribute_column` is the `codis_attribute` of the
   `codis_station_attributes` seed, left-joined on station_id:

       cwb         → 有人站  (CWA manned station)
       agr         → 農業站  (agricultural station)
       auto        → 自動站  (automatic station)
       not listed  → 其他

   This replaces the station_id prefix rule (46 → 有人站, C0/C1 → 自動站,
   anything else → 農業雨量站). That rule labelled 210 agricultural stations
   that measure temperature, humidity and wind as rain-fall stations, and
   gave the same label to 125 stations CODiS does not classify at all.
   Bronze still stores the prefix-based value in `observations.station_type`;
   staging does not expose it.
---------------------------------------------------------------------------- #}
{% macro station_type_label(codis_attribute_column) %}
    case {{ codis_attribute_column }}
        when 'cwb'  then '有人站'
        when 'agr'  then '農業站'
        when 'auto' then '自動站'
        else '其他'
    end
{% endmacro %}
