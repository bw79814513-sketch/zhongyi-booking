-- Security Advisor: 两个不带 security definer 的小工具函数也固定 search_path
alter function public._err(text, text) set search_path = public;
alter function public._phone(text) set search_path = public;
