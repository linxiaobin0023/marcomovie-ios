package com.github.catvod.utils;

import com.google.gson.Gson;
import com.google.gson.JsonElement;
import com.google.gson.JsonParser;

import org.json.JSONArray;
import org.json.JSONObject;

import java.lang.reflect.Type;

/** CatVod 契约层：Gson 转发（parse 返回 JsonElement，对齐 FongMi Json）。 */
public class Json {
    private static final Gson GSON = new Gson();

    public static boolean isJson(String text) {
        if (text == null) return false;
        String trimmed = text.trim();
        return (trimmed.startsWith("{") && trimmed.endsWith("}"))
                || (trimmed.startsWith("[") && trimmed.endsWith("]"));
    }

    public static JsonElement parse(String text) {
        return JsonParser.parseString(text);
    }

    public static String toJson(Object object) {
        return GSON.toJson(object);
    }

    public static <T> T fromJson(String json, Class<T> classOfT) {
        return GSON.fromJson(json, classOfT);
    }

    public static <T> T fromJson(String json, Type typeOfT) {
        return GSON.fromJson(json, typeOfT);
    }

    public static JSONObject safeObject(String text) {
        try {
            return new JSONObject(text);
        } catch (Exception e) {
            return new JSONObject();
        }
    }

    public static JSONArray safeArray(String text) {
        try {
            return new JSONArray(text);
        } catch (Exception e) {
            return new JSONArray();
        }
    }

    public static String safeString(JSONObject object, String key) {
        return object == null ? "" : object.optString(key, "");
    }
}
