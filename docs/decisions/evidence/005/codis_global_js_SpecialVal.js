// Excerpt of https://codis.cwa.gov.tw/Common/global.js (asset version ?06231715),
// retrieved 2026-12-15. Source: Central Weather Administration (中央氣象署), CODiS.
// Two parts of the function SpecialVal(), which the CODiS site uses to turn
// stored values into the symbols it displays: (1) the handling of the "f"
// companion fields, (2) the special-value tables. Kept as evidence for
// ADR-005; no code in this repository uses it. "[...]" marks omitted lines.

    let value = null
    let mark_text = ''
    let show_mark_empty = global.vm && global.vm.$refs && global.vm.$refs['stn-tool'] && global.vm.$refs['stn-tool'].show_mark_empty
    valueArr.forEach((v, i) => {
        if (i === 0) {
            value = valueArr[i]
        } else if (value !== null && typeof value === 'object' && value[v] !== void 0) {
            if (show_mark_empty && value[v + 'f'] > 0) {
                mark_text = '<em>*</em>'
            }
            value = value[v]
        } else {
            value = null
            console.log("NotFound: ", valueArr)
        }
    })

    // [...]

    let map_value = {
        WindDirection: {
            999.9: "V", // 風向不定 //WindDirection.mean
        },
        Precipitation: {
            "-9.8": "T", // 雨跡 //Precipitation.accumulation, PrecipitationDuration.total, Precipitation.tenMinutelyMaximum, Precipitation.sixtyMinutelyMaximum
            "-9.5": "X", // 故障 //Precipitation.accumulation, PrecipitationDuration.total, Precipitation.tenMinutelyMaximum, Precipitation.sixtyMinutelyMaximum
            "-999.9": "/", // 降水時數 PrecpHour
        },
        SunShine: {
            "-9.7": "/", // 不明 //SunshineDuration.total
            "-9.6": "&", // 累積於後
            "-9.5": "X", // 故障 //SunshineDuration.total
        },
        radiation: {
            "-9.95": "X", // 故障 //globalSolarRadiation.accumulation, solarRadiation.accumulation
            "-9.97": "X", // 故障 //globalSolarRadiation.accumulation, solarRadiation.accumulation
            "-9.91": "X", // 故障 //globalSolarRadiation.accumulation, solarRadiation.accumulation
        },
        cloud: {
            "-9.7": "/", // 不明 //totalCloudAmount, totalCloudAmount.mean
        },
        SoilTemp: {
            "-99.5": "/", // 缺值
        },
    }

    if (
        typeof map_value[type] !== "undefined" &&
        typeof map_value[type][value] !== "undefined"
    ) {
        return returnVal === undefined ? map_value[type][value] : returnVal
    }

    let map_digit = {
        1: "X", // 表故障
        5: "X", // 表故障
        7: "/", // 表不明
        6: "&", // 表累積於後
        9: "X", // 表故障
    }

    // 針對無法取代的特殊值，進行檢查及取代
    if (!["DontChange"].includes(type) && value < -90) {
        let last_digit = String(value).substr(-1)
        if (typeof map_digit[last_digit] !== "undefined") {
            return returnVal === undefined ? map_digit[last_digit] : returnVal
        }
    }
