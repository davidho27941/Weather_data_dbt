{# ----------------------------------------------------------------------------
   station_type_label

   Station classification, using CODiS's four categories and their names.
   One rule for every model, so a station carries the same label in the
   dimension, the 10-minute fact and the rollups.

   Arguments:
     codis_attribute_column  `codis_attribute` of the `codis_station_attributes`
                             seed, left-joined on station_id
     station_id_column       the station ID

       cwb                        → 署屬有人站
       auto, station ID 'C0…'     → 自動氣象站
       auto, station ID 'C1…'     → 自動雨量站
       agr                        → 農業站
       anything else              → 其他

   The CODiS station list returns one `auto` attribute for both kinds of
   automatic station. They are told apart by the station code, as CODiS
   documents it (https://codis.cwa.gov.tw/pdf_data/Readme.pdf, Ver.2025.12.31):
   'C0' = 自動氣象站, 'C1' = 自動雨量站. One `auto` station has neither prefix
   (CAW010 東引). The document does not say which kind it is, so it is 其他.

   This replaces the station_id prefix rule (46 → 有人站, C0/C1 → 自動站,
   anything else → 農業雨量站). That rule labelled 210 agricultural stations
   that measure temperature, humidity and wind as rain-fall stations, and
   gave the same label to 127 stations CODiS does not list at all.
   Bronze still stores the prefix-based value in `observations.station_type`;
   staging does not expose it.
---------------------------------------------------------------------------- #}
{% macro station_type_label(codis_attribute_column, station_id_column) %}
    case
        when {{ codis_attribute_column }} = 'cwb' then '署屬有人站'
        when {{ codis_attribute_column }} = 'auto'
         and starts_with({{ station_id_column }}, 'C0') then '自動氣象站'
        when {{ codis_attribute_column }} = 'auto'
         and starts_with({{ station_id_column }}, 'C1') then '自動雨量站'
        when {{ codis_attribute_column }} = 'agr' then '農業站'
        else '其他'
    end
{% endmacro %}
