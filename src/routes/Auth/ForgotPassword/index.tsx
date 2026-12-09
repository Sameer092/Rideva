import React, { useEffect, useRef, useState } from 'react';
import { View, Text, ScrollView, KeyboardAvoidingView, Platform, TouchableOpacity, StyleSheet, Alert } from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';
import { connect } from 'react-redux';
import { Formik } from 'formik';
import * as Yup from 'yup';
import Icon from '@expo/vector-icons/Ionicons';
import colors from '@colors';
import { Bold, Regular, SemiBold } from '@fonts';
import { wp, hp } from '@utils/utilities';
import { Button, TextField, Header } from '@components/common';
import { emailRule, newPasswordRule, recoveryCodeRule, PASSWORD_MIN } from '@utils/validation';
import * as AuthActions from '@store/Auth/actions';
import * as LoaderActions from '@store/Loader/actions';

const emailSchema = Yup.object().shape({ email: emailRule });
const resetSchema = Yup.object().shape({ code: recoveryCodeRule, password: newPasswordRule });

let enhancer = connect(null, { ...AuthActions, ...LoaderActions });

function ForgotPassword({ navigation, forgotPassword, verifyRecoveryCode, finishPasswordReset, cancelRecovery, showHUD, hideHUD }) {
  const [email, setEmail] = useState(null);
  const verified = useRef(false);
  const done = useRef(false);

  useEffect(() => {
    return () => {
      if (!done.current) cancelRecovery().catch(() => {});
    };
  }, [cancelRecovery]);

  const sendCode = async (values) => {
    showHUD();
    try {
      await forgotPassword(values.email);
      verified.current = false;
      setEmail(values.email.trim());
    } catch (e) {
      Alert.alert('Error', e.message || 'Please try again.');
    } finally {
      hideHUD();
    }
  };

  const reset = async (values) => {
    showHUD();
    try {
      if (!verified.current) {
        await verifyRecoveryCode(email, values.code);
        verified.current = true;
      }
      await finishPasswordReset(values.password);
      done.current = true;
    } catch (e) {
      Alert.alert(
        verified.current ? "Couldn't set password" : 'Code not accepted',
        verified.current ? e.message || 'Please try another password.' : 'The code is wrong or has expired. Check it or request a new one.',
      );
    } finally {
      hideHUD();
    }
  };

  return (
    <SafeAreaView style={styles.safe}>
      <Header title="Reset password" onBack={() => navigation.goBack()} />
      <KeyboardAvoidingView behavior={Platform.OS === 'ios' ? 'padding' : undefined} style={styles.flex}>
        <ScrollView contentContainerStyle={styles.body} keyboardShouldPersistTaps="handled">
          <View style={styles.iconBox}>
            <Icon name="key-outline" size={wp(8)} color={colors.primary} />
          </View>

          {!email ? (
            <>
              <Text style={styles.title}>Forgot your password?</Text>
              <Text style={styles.subtitle}>Enter your email and we'll send you a reset code.</Text>
              <Formik initialValues={{ email: '' }} validationSchema={emailSchema} onSubmit={sendCode}>
                {({ handleChange, handleSubmit, values, errors, touched }) => (
                  <View style={styles.form}>
                    <TextField label="Email" placeholder="you@example.com" value={values.email} onChangeText={handleChange('email')} keyboardType="email-address" autoCapitalize="none" icon="mail-outline" error={touched.email && errors.email} />
                    <Button label="Send reset code" onPress={handleSubmit} />
                  </View>
                )}
              </Formik>
            </>
          ) : (
            <>
              <Text style={styles.title}>Check your inbox</Text>
              <Text style={styles.subtitle}>If an account exists for {email}, we sent it a code. Enter the code and choose a new password.</Text>
              <Formik initialValues={{ code: '', password: '' }} validationSchema={resetSchema} onSubmit={reset}>
                {({ handleChange, handleSubmit, values, errors, touched }) => (
                  <View style={styles.form}>
                    <TextField label="Code from the email" placeholder="123456" value={values.code} onChangeText={handleChange('code')} keyboardType="number-pad" autoCapitalize="none" icon="keypad-outline" error={touched.code && errors.code} />
                    <TextField label="New password" placeholder={`At least ${PASSWORD_MIN} characters`} value={values.password} onChangeText={handleChange('password')} password icon="lock-closed-outline" error={touched.password && errors.password} />
                    <Button label="Set new password" onPress={handleSubmit} />
                  </View>
                )}
              </Formik>
              <TouchableOpacity style={styles.again} onPress={() => setEmail(null)}>
                <Text style={styles.againText}>Use a different email or resend</Text>
              </TouchableOpacity>
            </>
          )}
        </ScrollView>
      </KeyboardAvoidingView>
    </SafeAreaView>
  );
}

export default enhancer(ForgotPassword);

const styles = StyleSheet.create({
  safe: {
    flex: 1,
    backgroundColor: colors.background
  },
  flex: {
    flex: 1
  },
  body: {
    flexGrow: 1,
    padding: wp(6),
    justifyContent: 'center'
  },
  iconBox: {
    width: wp(16),
    height: wp(16),
    borderRadius: wp(5),
    backgroundColor: colors.primarySoft,
    alignItems: 'center',
    justifyContent: 'center',
    marginBottom: hp(2)
  },
  title: {
    fontWeight: Bold,
    fontSize: wp(6),
    color: colors.txtDark
  },
  subtitle: {
    fontWeight: Regular,
    fontSize: wp(3.6),
    color: colors.txtSecondary,
    marginTop: hp(0.5),
    marginBottom: hp(3)
  },
  form: {},
  again: {
    alignSelf: 'center',
    paddingVertical: hp(2)
  },
  againText: {
    fontWeight: SemiBold,
    fontSize: wp(3.6),
    color: colors.primary
  }
});
